// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.camera;

import android.annotation.SuppressLint;
import android.annotation.TargetApi;
import android.app.Activity;
import android.content.Context;
import android.graphics.ImageFormat;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CameraMetadata;
import android.hardware.camera2.CaptureFailure;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.TotalCaptureResult;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.RggbChannelVector;
import android.hardware.camera2.params.SessionConfiguration;
import android.media.CamcorderProfile;
import android.media.EncoderProfiles;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaRecorder;
import android.os.Build.VERSION_CODES;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.util.Log;
import android.util.Range;
import android.util.Size;
import android.view.Display;
import android.view.Surface;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.VisibleForTesting;
import io.flutter.BuildConfig;
import io.flutter.embedding.engine.systemchannels.PlatformChannel;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugins.camera.features.CameraFeature;
import io.flutter.plugins.camera.features.CameraFeatureFactory;
import io.flutter.plugins.camera.features.CameraFeatures;
import io.flutter.plugins.camera.features.Point;
import io.flutter.plugins.camera.features.autofocus.AutoFocusFeature;
import io.flutter.plugins.camera.features.autofocus.FocusMode;
import io.flutter.plugins.camera.features.exposurelock.ExposureLockFeature;
import io.flutter.plugins.camera.features.exposurelock.ExposureMode;
import io.flutter.plugins.camera.features.exposureoffset.ExposureOffsetFeature;
import io.flutter.plugins.camera.features.exposurepoint.ExposurePointFeature;
import io.flutter.plugins.camera.features.flash.FlashFeature;
import io.flutter.plugins.camera.features.flash.FlashMode;
import io.flutter.plugins.camera.features.focuspoint.FocusPointFeature;
import io.flutter.plugins.camera.features.fpsrange.FpsRangeFeature;
import io.flutter.plugins.camera.features.jpegquality.JpegQualityFeature;
import io.flutter.plugins.camera.features.resolution.ResolutionFeature;
import io.flutter.plugins.camera.features.resolution.ResolutionPreset;
import io.flutter.plugins.camera.features.sensororientation.DeviceOrientationManager;
import io.flutter.plugins.camera.features.whitebalance.WhiteBalanceMode;
import io.flutter.plugins.camera.features.zoomlevel.ZoomLevelFeature;
import io.flutter.plugins.camera.features.manualsettings.ManualExposureTimeFeature;
import io.flutter.plugins.camera.features.manualsettings.ManualFocusDistanceFeature;
import io.flutter.plugins.camera.features.manualsettings.ManualIsoFeature;
import io.flutter.plugins.camera.media.ImageStreamReader;
import io.flutter.plugins.camera.media.MediaRecorderBuilder;
import io.flutter.plugins.camera.types.CameraCaptureProperties;
import io.flutter.plugins.camera.types.CaptureTimeoutsWrapper;
import io.flutter.view.TextureRegistry.SurfaceTextureEntry;
import java.io.File;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

@FunctionalInterface
interface ErrorCallback {
  void onError(String errorCode, String errorMessage);
}

class Camera
    implements CameraCaptureCallback.CameraCaptureStateListener,
        ImageReader.OnImageAvailableListener {
  private static final String TAG = "Camera";

  /**
   * Holds all of the camera features/settings and will be used to update the request builder when
   * one changes.
   */
  CameraFeatures cameraFeatures;

  /** Manual exposure time feature for controlling shutter speed */
  private ManualExposureTimeFeature manualExposureTimeFeature;

  /** Manual focus distance feature for controlling focus distance */
  private ManualFocusDistanceFeature manualFocusDistanceFeature;

  /** Manual ISO feature for controlling ISO sensitivity */
  private ManualIsoFeature manualIsoFeature;

  private int imageFormatGroup;

  /**
   * Takes an input/output surface and orients the recording correctly. This is needed because
   * switching cameras while recording causes the wrong orientation.
   */
  @VisibleForTesting VideoRenderer videoRenderer;

  /**
   * Whether or not the camera aligns with the initial way the camera was facing if the camera was
   * flipped.
   */
  @VisibleForTesting int initialCameraFacing;

  @VisibleForTesting final SurfaceTextureEntry flutterTexture;
  private final VideoCaptureSettings videoCaptureSettings;
  private final Context applicationContext;
  final DartMessenger dartMessenger;
  private CameraProperties cameraProperties;
  private final CameraFeatureFactory cameraFeatureFactory;
  private final Activity activity;

  /** A {@link CameraCaptureSession.CaptureCallback} that handles events related to JPEG capture. */
  private final CameraCaptureCallback cameraCaptureCallback;

  /** A {@link Handler} for running tasks in the background. */
  Handler backgroundHandler;

  /** An additional thread for running tasks that shouldn't block the UI. */
  private HandlerThread backgroundHandlerThread;

  /**
   * Completed by {@link CameraDevice.StateCallback#onClosed}, which the framework dispatches on
   * [backgroundHandler]. Set when the camera is opened and waited on before that thread is stopped,
   * because the close is asynchronous: quitting first makes the framework post the callback to a
   * dead looper.
   */
  @Nullable private CountDownLatch deviceClosed;

  /** How long {@link #awaitDeviceClosed} waits for the callback before giving up. */
  private static final long DEVICE_CLOSE_TIMEOUT_MS = 500;
  CameraDeviceWrapper cameraDevice;
  CameraCaptureSession captureSession;
  @VisibleForTesting ImageReader pictureImageReader;
  ImageStreamReader imageStreamReader;

  /** {@link CaptureRequest.Builder} for the camera preview */
  CaptureRequest.Builder previewRequestBuilder;

  @VisibleForTesting MediaRecorder mediaRecorder;

  /** True when recording video. */
  boolean recordingVideo;

  /** True when the preview is paused. */
  @VisibleForTesting boolean pausedPreview;

  /** File used for still image capture (takePicture). */
  private File captureFile;

  /**
   * File used for video recording. Kept separate from {@link #captureFile} so that calling
   * takePicture() during an active recording does not overwrite the video path returned by
   * stopVideoRecording().
   */
  private File videoCaptureFile;

  /** Holds the current capture timeouts */
  private CaptureTimeoutsWrapper captureTimeouts;

  /** Holds the last known capture properties */
  private CameraCaptureProperties captureProps;

  Messages.Result<String> flutterResult;

  /** A CameraDeviceWrapper implementation that forwards calls to a CameraDevice. */
  private class DefaultCameraDeviceWrapper implements CameraDeviceWrapper {
    private final CameraDevice cameraDevice;

    DefaultCameraDeviceWrapper(CameraDevice cameraDevice) {
      this.cameraDevice = cameraDevice;
    }

    @NonNull
    @Override
    public CaptureRequest.Builder createCaptureRequest(int templateType)
        throws CameraAccessException {
      return cameraDevice.createCaptureRequest(templateType);
    }

    @SuppressLint("UseRequiresApi")
    @TargetApi(VERSION_CODES.P)
    @Override
    public void createCaptureSession(SessionConfiguration config) throws CameraAccessException {
      cameraDevice.createCaptureSession(config);
    }

    @SuppressWarnings("deprecation")
    @Override
    public void createCaptureSession(
        @NonNull List<Surface> outputs,
        @NonNull CameraCaptureSession.StateCallback callback,
        @Nullable Handler handler)
        throws CameraAccessException {
      cameraDevice.createCaptureSession(outputs, callback, backgroundHandler);
    }

    @Override
    public void close() {
      cameraDevice.close();
    }
  }

  public static class VideoCaptureSettings {
    @NonNull public final ResolutionPreset resolutionPreset;
    public final boolean enableAudio;
    @Nullable public final Integer fps;
    @Nullable public final Integer videoBitrate;
    @Nullable public final Integer audioBitrate;

    public VideoCaptureSettings(
        @NonNull ResolutionPreset resolutionPreset,
        boolean enableAudio,
        @Nullable Integer fps,
        @Nullable Integer videoBitrate,
        @Nullable Integer audioBitrate) {
      this.resolutionPreset = resolutionPreset;
      this.enableAudio = enableAudio;
      this.fps = fps;
      this.videoBitrate = videoBitrate;
      this.audioBitrate = audioBitrate;
    }

    public VideoCaptureSettings(@NonNull ResolutionPreset resolutionPreset, boolean enableAudio) {
      this(resolutionPreset, enableAudio, null, null, null);
    }
  }

  public Camera(
      final Activity activity,
      final SurfaceTextureEntry flutterTexture,
      final CameraFeatureFactory cameraFeatureFactory,
      final DartMessenger dartMessenger,
      final CameraProperties cameraProperties,
      final VideoCaptureSettings videoCaptureSettings) {

    if (activity == null) {
      throw new IllegalStateException("No activity available!");
    }
    this.activity = activity;
    this.flutterTexture = flutterTexture;
    this.dartMessenger = dartMessenger;
    this.applicationContext = activity.getApplicationContext();
    this.cameraProperties = cameraProperties;
    this.cameraFeatureFactory = cameraFeatureFactory;
    this.videoCaptureSettings = videoCaptureSettings;
    this.cameraFeatures =
        CameraFeatures.init(
            cameraFeatureFactory,
            cameraProperties,
            activity,
            dartMessenger,
            videoCaptureSettings.resolutionPreset);

    // Initialize manual exposure time feature
    this.manualExposureTimeFeature = new ManualExposureTimeFeature(cameraProperties);

    // Initialize manual focus distance feature
    this.manualFocusDistanceFeature = new ManualFocusDistanceFeature(cameraProperties);

    // Initialize manual ISO feature
    this.manualIsoFeature = new ManualIsoFeature(cameraProperties);

    // Create capture callback.
    captureTimeouts = new CaptureTimeoutsWrapper(3000, 3000);
    captureProps = new CameraCaptureProperties();
    cameraCaptureCallback = CameraCaptureCallback.create(this, captureTimeouts, captureProps);

    startBackgroundThread();
  }

  @Override
  public void onConverged() {
    takePictureAfterPrecapture();
  }

  @Override
  public void onPrecapture() {
    runPrecaptureSequence();
  }

  /**
   * Updates the builder settings with all of the available features.
   *
   * @param requestBuilder request builder to update.
   */
  void updateBuilderSettings(CaptureRequest.Builder requestBuilder) {
    // Check if any manual controls are active FIRST
    boolean hasManualExposureTime = manualExposureTimeFeature != null && manualExposureTimeFeature.getValue() != null && manualExposureTimeFeature.getValue() > 0;
    boolean hasManualIso = manualIsoFeature != null && manualIsoFeature.getValue() != null && manualIsoFeature.getValue() > 0;
    boolean hasManualFocus = manualFocusDistanceFeature != null && manualFocusDistanceFeature.getValue() != null && manualFocusDistanceFeature.getValue() > 0.0;
    
    // Debug logging to understand the state
    Log.d(TAG, "updateBuilderSettings - hasManualExposureTime: " + hasManualExposureTime + 
          ", hasManualIso: " + hasManualIso + ", hasManualFocus: " + hasManualFocus);
    
    // FIRST: Let all camera features apply their settings (including exposure offset)
    // This ensures exposure offset is set with proper defaults and control modes
    for (CameraFeature<?> feature : cameraFeatures.getAllFeatures()) {
      feature.updateBuilder(requestBuilder);
    }
    
    // THEN: Only override control modes if we actually have manual exposure controls
    // This prevents us from interfering with exposure offset when no manual controls are active
    if (hasManualExposureTime || hasManualIso) {
      // Any manual exposure control requires turning off auto exposure
      Log.d(TAG, "Overriding to manual exposure mode (CONTROL_MODE_OFF, CONTROL_AE_MODE_OFF)");
      requestBuilder.set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_OFF);
      requestBuilder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_OFF);
      
      // Apply manual exposure controls
      if (hasManualExposureTime) {
        long exposureTimeNs = manualExposureTimeFeature.getValue() * 1000L;
        Log.d(TAG, "Applying manual exposure time: " + exposureTimeNs + "ns");
        requestBuilder.set(CaptureRequest.SENSOR_EXPOSURE_TIME, exposureTimeNs);
      }
      
      if (hasManualIso) {
        Log.d(TAG, "Applying manual ISO: " + manualIsoFeature.getValue());
        requestBuilder.set(CaptureRequest.SENSOR_SENSITIVITY, manualIsoFeature.getValue());
      }
    } else {
      // No manual exposure controls - don't interfere with exposure offset
      Log.d(TAG, "No manual exposure controls active - letting exposure offset control modes");
    }
    
    // Manual focus distance is independent of exposure controls
    if (hasManualFocus && manualFocusDistanceFeature.checkIsSupported()) {
      requestBuilder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_OFF);
      
      Float minFocus = cameraProperties.getLensInfoMinimumFocusDistance();
      if (minFocus != null && minFocus > 0) {
        // Convert normalized distance (0.0 to 1.0) to actual distance
        // 0.0 = closest focus distance, 1.0 = infinity (0.0 diopters)
        float focusDistance = (float) (minFocus * (1.0 - manualFocusDistanceFeature.getValue()));
        Log.d(TAG, "Applying manual focus distance: " + focusDistance);
        requestBuilder.set(CaptureRequest.LENS_FOCUS_DISTANCE, focusDistance);
      }
    }
  }

  private void prepareMediaRecorder(String outputFilePath) throws IOException {
    Log.i(TAG, "prepareMediaRecorder");

    if (mediaRecorder != null) {
      mediaRecorder.release();
    }
    closeRenderer();

    final PlatformChannel.DeviceOrientation lockedOrientation =
        cameraFeatures.getSensorOrientation().getLockedCaptureOrientation();

    MediaRecorderBuilder mediaRecorderBuilder;

    // TODO(camsim99): Revert changes that allow legacy code to be used when recordingProfile
    // is null once this has largely been fixed on the Android side.
    // https://github.com/flutter/flutter/issues/119668
    if (SdkCapabilityChecker.supportsEncoderProfiles() && getRecordingProfile() != null) {
      mediaRecorderBuilder =
          new MediaRecorderBuilder(
              getRecordingProfile(),
              new MediaRecorderBuilder.RecordingParameters(
                  outputFilePath,
                  videoCaptureSettings.fps,
                  videoCaptureSettings.videoBitrate,
                  videoCaptureSettings.audioBitrate));
    } else {
      mediaRecorderBuilder =
          new MediaRecorderBuilder(
              getRecordingProfileLegacy(),
              new MediaRecorderBuilder.RecordingParameters(
                  outputFilePath,
                  videoCaptureSettings.fps,
                  videoCaptureSettings.videoBitrate,
                  videoCaptureSettings.audioBitrate));
    }

    mediaRecorder =
        mediaRecorderBuilder
            .setEnableAudio(videoCaptureSettings.enableAudio)
            .setMediaOrientation(
                lockedOrientation == null
                    ? getDeviceOrientationManager().getVideoOrientation()
                    : getDeviceOrientationManager().getVideoOrientation(lockedOrientation))
            .build();
  }

  /**
   * Updates the FpsRange camera features with the appropriate FPS range. It sets the minimum and
   * maximum fps range to the same value, as that's what is recommended for video recording.
   */
  private void setFpsCameraFeatureForRecording(CameraProperties cameraProperties) {
    Integer recordingFps = null;

    if (videoCaptureSettings.fps != null && videoCaptureSettings.fps.intValue() > 0) {
      recordingFps = videoCaptureSettings.fps;
    } else {

      if (SdkCapabilityChecker.supportsEncoderProfiles()) {
        EncoderProfiles encoderProfiles = getRecordingProfile();
        if (encoderProfiles != null && encoderProfiles.getVideoProfiles().size() > 0) {
          recordingFps = encoderProfiles.getVideoProfiles().get(0).getFrameRate();
        }
      } else {
        CamcorderProfile camcorderProfile = getRecordingProfileLegacy();
        recordingFps = null != camcorderProfile ? camcorderProfile.videoFrameRate : null;
      }
    }

    if (recordingFps != null && recordingFps.intValue() > 0) {

      final FpsRangeFeature fpsRange = new FpsRangeFeature(cameraProperties);
      fpsRange.setValue(new Range<Integer>(recordingFps, recordingFps));
      this.cameraFeatures.setFpsRange(fpsRange);
    }
  }

  @SuppressLint("MissingPermission")
  public void open(Integer imageFormatGroup) throws CameraAccessException {
    this.imageFormatGroup = imageFormatGroup;
    final ResolutionFeature resolutionFeature = cameraFeatures.getResolution();

    if (!resolutionFeature.checkIsSupported()) {
      // Tell the user that the camera they are trying to open is not supported,
      // as its {@link android.media.CamcorderProfile} cannot be fetched due to the name
      // not being a valid parsable integer.
      dartMessenger.sendCameraErrorEvent(
          "Camera with name \""
              + cameraProperties.getCameraName()
              + "\" is not supported by this plugin.");
      return;
    }

    // Always capture using JPEG format.
    pictureImageReader =
        ImageReader.newInstance(
            resolutionFeature.getCaptureSize().getWidth(),
            resolutionFeature.getCaptureSize().getHeight(),
            ImageFormat.JPEG,
            1);

    imageStreamReader =
        new ImageStreamReader(
            resolutionFeature.getPreviewSize().getWidth(),
            resolutionFeature.getPreviewSize().getHeight(),
            this.imageFormatGroup,
            1);

    // Open the camera.
    CameraManager cameraManager = CameraUtils.getCameraManager(activity);
    deviceClosed = new CountDownLatch(1);
    cameraManager.openCamera(
        cameraProperties.getCameraName(),
        new CameraDevice.StateCallback() {
          @Override
          public void onOpened(@NonNull CameraDevice device) {
            cameraDevice = new DefaultCameraDeviceWrapper(device);
            try {
              // only send initialization if we werent already recording and switching cameras
              Runnable onSuccess =
                  recordingVideo
                      ? null
                      : () ->
                          dartMessenger.sendCameraInitializedEvent(
                              resolutionFeature.getPreviewSize().getWidth(),
                              resolutionFeature.getPreviewSize().getHeight(),
                              cameraFeatures.getExposureLock().getValue(),
                              cameraFeatures.getAutoFocus().getValue(),
                              cameraFeatures.getWhiteBalance().getValue(),
                              cameraFeatures.getExposurePoint().checkIsSupported(),
                              cameraFeatures.getFocusPoint().checkIsSupported());
              startPreview(onSuccess);
            } catch (Exception e) {
              String message =
                  (e.getMessage() == null)
                      ? (e.getClass().getName() + " occurred while opening camera.")
                      : e.getMessage();
              if (BuildConfig.DEBUG) {
                Log.i(TAG, "open | onOpened error: " + message);
              }
              dartMessenger.sendCameraErrorEvent(message);
              close();
            }
          }

          @Override
          public void onClosed(@NonNull CameraDevice camera) {
            Log.i(TAG, "open | onClosed");

            // Prevents calls to methods that would otherwise result in IllegalStateException
            // exceptions.
            cameraDevice = null;
            closeCaptureSession();
            dartMessenger.sendCameraClosingEvent();

            // Last: the caller waiting in stopAndReleaseCamera only needs to know that this
            // callback has run to completion, since it is about to stop this thread.
            final CountDownLatch closed = deviceClosed;
            if (closed != null) {
              closed.countDown();
            }
          }

          @Override
          public void onDisconnected(@NonNull CameraDevice cameraDevice) {
            Log.i(TAG, "open | onDisconnected");

            close();
            dartMessenger.sendCameraErrorEvent("The camera was disconnected.");
          }

          @Override
          public void onError(@NonNull CameraDevice cameraDevice, int errorCode) {
            Log.i(TAG, "open | onError");

            close();
            String errorDescription;
            switch (errorCode) {
              case ERROR_CAMERA_IN_USE:
                errorDescription = "The camera device is in use already.";
                break;
              case ERROR_MAX_CAMERAS_IN_USE:
                errorDescription = "Max cameras in use";
                break;
              case ERROR_CAMERA_DISABLED:
                errorDescription = "The camera device could not be opened due to a device policy.";
                break;
              case ERROR_CAMERA_DEVICE:
                errorDescription = "The camera device has encountered a fatal error";
                break;
              case ERROR_CAMERA_SERVICE:
                errorDescription = "The camera service has encountered a fatal error.";
                break;
              default:
                errorDescription = "Unknown camera error";
            }
            dartMessenger.sendCameraErrorEvent(errorDescription);
          }
        },
        backgroundHandler);
  }

  @VisibleForTesting
  void createCaptureSession(int templateType, Surface... surfaces) throws CameraAccessException {
    createCaptureSession(templateType, null, surfaces);
  }

  private void createCaptureSession(
      int templateType, Runnable onSuccessCallback, Surface... surfaces)
      throws CameraAccessException {
    // Close any existing capture session.
    captureSession = null;

    // Create a new capture builder.
    previewRequestBuilder = cameraDevice.createCaptureRequest(templateType);

    // Build Flutter surface to render to.
    ResolutionFeature resolutionFeature = cameraFeatures.getResolution();
    SurfaceTexture surfaceTexture = flutterTexture.surfaceTexture();
    surfaceTexture.setDefaultBufferSize(
        resolutionFeature.getPreviewSize().getWidth(),
        resolutionFeature.getPreviewSize().getHeight());
    Surface flutterSurface = new Surface(surfaceTexture);
    previewRequestBuilder.addTarget(flutterSurface);

    List<Surface> remainingSurfaces = Arrays.asList(surfaces);
    if (templateType != CameraDevice.TEMPLATE_PREVIEW) {
      // If it is not preview mode, add all surfaces as targets
      // except the surface used for still capture as this should
      // not be part of a repeating request.
      Surface pictureImageReaderSurface = pictureImageReader.getSurface();
      for (Surface surface : remainingSurfaces) {
        if (surface == pictureImageReaderSurface) {
          continue;
        }
        previewRequestBuilder.addTarget(surface);
      }
    }

    // Update camera regions.
    Size cameraBoundaries =
        CameraRegionUtils.getCameraBoundaries(cameraProperties, previewRequestBuilder);
    cameraFeatures.getExposurePoint().setCameraBoundaries(cameraBoundaries);
    cameraFeatures.getFocusPoint().setCameraBoundaries(cameraBoundaries);

    // Prepare the callback.
    CameraCaptureSession.StateCallback callback =
        new CameraCaptureSession.StateCallback() {
          boolean captureSessionClosed = false;

          @Override
          public void onConfigured(@NonNull CameraCaptureSession session) {
            Log.i(TAG, "CameraCaptureSession onConfigured");
            // Camera was already closed.
            if (cameraDevice == null || captureSessionClosed) {
              dartMessenger.sendCameraErrorEvent("The camera was closed during configuration.");
              return;
            }
            captureSession = session;

            Log.i(TAG, "Updating builder settings");
            updateBuilderSettings(previewRequestBuilder);

            refreshPreviewCaptureSession(
                onSuccessCallback, (code, message) -> dartMessenger.sendCameraErrorEvent(message));
          }

          @Override
          public void onConfigureFailed(@NonNull CameraCaptureSession cameraCaptureSession) {
            Log.i(TAG, "CameraCaptureSession onConfigureFailed");
            dartMessenger.sendCameraErrorEvent("Failed to configure camera session.");
          }

          @Override
          public void onClosed(@NonNull CameraCaptureSession session) {
            Log.i(TAG, "CameraCaptureSession onClosed");
            captureSessionClosed = true;
          }
        };

    // Start the session.
    if (SdkCapabilityChecker.supportsSessionConfiguration()) {
      // Collect all surfaces to render to.
      List<OutputConfiguration> configs = new ArrayList<>();
      configs.add(new OutputConfiguration(flutterSurface));
      for (Surface surface : remainingSurfaces) {
        configs.add(new OutputConfiguration(surface));
      }
      createCaptureSessionWithSessionConfig(configs, callback);
    } else {
      // Collect all surfaces to render to.
      List<Surface> surfaceList = new ArrayList<>();
      surfaceList.add(flutterSurface);
      surfaceList.addAll(remainingSurfaces);
      createCaptureSession(surfaceList, callback);
    }
  }

  @SuppressLint("UseRequiresApi")
  @TargetApi(VERSION_CODES.P)
  private void createCaptureSessionWithSessionConfig(
      List<OutputConfiguration> outputConfigs, CameraCaptureSession.StateCallback callback)
      throws CameraAccessException {
    cameraDevice.createCaptureSession(
        new SessionConfiguration(
            SessionConfiguration.SESSION_REGULAR,
            outputConfigs,
            Executors.newSingleThreadExecutor(),
            callback));
  }

  @SuppressWarnings("deprecation")
  private void createCaptureSession(
      List<Surface> surfaces, CameraCaptureSession.StateCallback callback)
      throws CameraAccessException {
    cameraDevice.createCaptureSession(surfaces, callback, backgroundHandler);
  }

  // Send a repeating request to refresh  capture session.
  void refreshPreviewCaptureSession(
      @Nullable Runnable onSuccessCallback, @NonNull ErrorCallback onErrorCallback) {
    Log.i(TAG, "refreshPreviewCaptureSession");

    if (captureSession == null) {
      Log.i(
          TAG,
          "refreshPreviewCaptureSession: captureSession not yet initialized, "
              + "skipping preview capture session refresh.");
      return;
    }

    try {
      if (!pausedPreview) {
        captureSession.setRepeatingRequest(
            previewRequestBuilder.build(), cameraCaptureCallback, backgroundHandler);
      }

      if (onSuccessCallback != null) {
        onSuccessCallback.run();
      }

    } catch (IllegalStateException e) {
      onErrorCallback.onError("cameraAccess", "Camera is closed: " + e.getMessage());
    } catch (CameraAccessException e) {
      onErrorCallback.onError("cameraAccess", e.getMessage());
    }
  }

  private void startCapture(boolean record, boolean stream) throws CameraAccessException {
    List<Surface> surfaces = new ArrayList<>();
    Runnable successCallback = null;
    if (record) {
      surfaces.add(mediaRecorder.getSurface());
      successCallback = () -> mediaRecorder.start();
    }
    if (stream && imageStreamReader != null) {
      surfaces.add(imageStreamReader.getSurface());
    }

    // Add pictureImageReader surface to allow for still capture
    // during recording/image streaming.
    surfaces.add(pictureImageReader.getSurface());

    createCaptureSession(
        CameraDevice.TEMPLATE_RECORD, successCallback, surfaces.toArray(new Surface[0]));
  }

  public void takePicture(@NonNull final Messages.Result<String> result) {
    // Only take one picture at a time.
    if (cameraCaptureCallback.getCameraState() != CameraState.STATE_PREVIEW) {
      result.error(
          new Messages.FlutterError(
              "captureAlreadyActive", "Picture is currently already being captured", null));
      return;
    }

    flutterResult = result;

    // Create temporary file.
    final File outputDir = applicationContext.getCacheDir();
    try {
      captureFile = File.createTempFile("CAP", ".jpg", outputDir);
      captureTimeouts.reset();
    } catch (IOException | SecurityException e) {
      dartMessenger.error(flutterResult, "cannotCreateFile", e.getMessage(), null);
      return;
    }

    // Listen for picture being taken.
    pictureImageReader.setOnImageAvailableListener(this, backgroundHandler);

    final AutoFocusFeature autoFocusFeature = cameraFeatures.getAutoFocus();
    final boolean isAutoFocusSupported = autoFocusFeature.checkIsSupported();
    if (isAutoFocusSupported && autoFocusFeature.getValue() == FocusMode.auto) {
      runPictureAutoFocus();
    } else {
      runPrecaptureSequence();
    }
  }

  /**
   * Run the precapture sequence for capturing a still image. This method should be called when a
   * response is received in {@link #cameraCaptureCallback} from lockFocus().
   */
  private void runPrecaptureSequence() {
    Log.i(TAG, "runPrecaptureSequence");
    try {
      // First set precapture state to idle or else it can hang in STATE_WAITING_PRECAPTURE_START.
      previewRequestBuilder.set(
          CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER,
          CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER_IDLE);
      captureSession.capture(
          previewRequestBuilder.build(), cameraCaptureCallback, backgroundHandler);

      // Repeating request to refresh preview session.
      refreshPreviewCaptureSession(
          null,
          (code, message) -> dartMessenger.error(flutterResult, "cameraAccess", message, null));

      // Start precapture.
      cameraCaptureCallback.setCameraState(CameraState.STATE_WAITING_PRECAPTURE_START);

      previewRequestBuilder.set(
          CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER,
          CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER_START);

      // Trigger one capture to start AE sequence.
      captureSession.capture(
          previewRequestBuilder.build(),
          createTriggerResetCallback(
              CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER,
              CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER_IDLE),
          backgroundHandler);

    } catch (CameraAccessException e) {
      e.printStackTrace();
    }
  }

  @VisibleForTesting
  CameraCaptureSession.CaptureCallback createTriggerResetCallback(
      final CaptureRequest.Key<Integer> triggerKey, final int triggerIdleValue) {
    return new CameraCaptureSession.CaptureCallback() {
      @Override
      public void onCaptureCompleted(
          @NonNull CameraCaptureSession session,
          @NonNull CaptureRequest request,
          @NonNull TotalCaptureResult result) {
        previewRequestBuilder.set(triggerKey, triggerIdleValue);
      }

      @Override
      public void onCaptureFailed(
          @NonNull CameraCaptureSession session,
          @NonNull CaptureRequest request,
          @NonNull CaptureFailure failure) {
        previewRequestBuilder.set(triggerKey, triggerIdleValue);
      }
    };
  }

  /**
   * Capture a still picture. This method should be called when a response is received {@link
   * #cameraCaptureCallback} from both lockFocus().
   */
  private void takePictureAfterPrecapture() {
    Log.i(TAG, "captureStillPicture");
    cameraCaptureCallback.setCameraState(CameraState.STATE_CAPTURING);

    if (cameraDevice == null) {
      return;
    }
    // This is the CaptureRequest.Builder that is used to take a picture.
    CaptureRequest.Builder stillBuilder;
    try {
      stillBuilder = cameraDevice.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE);
    } catch (CameraAccessException e) {
      dartMessenger.error(flutterResult, "cameraAccess", e.getMessage(), null);
      return;
    }
    stillBuilder.addTarget(pictureImageReader.getSurface());

    // Zoom.
    stillBuilder.set(
        CaptureRequest.SCALER_CROP_REGION,
        previewRequestBuilder.get(CaptureRequest.SCALER_CROP_REGION));

    // Have all features update the builder.
    updateBuilderSettings(stillBuilder);

    // Orientation.
    final PlatformChannel.DeviceOrientation lockedOrientation =
        cameraFeatures.getSensorOrientation().getLockedCaptureOrientation();
    stillBuilder.set(
        CaptureRequest.JPEG_ORIENTATION,
        lockedOrientation == null
            ? getDeviceOrientationManager().getPhotoOrientation()
            : getDeviceOrientationManager().getPhotoOrientation(lockedOrientation));

    CameraCaptureSession.CaptureCallback captureCallback =
        new CameraCaptureSession.CaptureCallback() {
          @Override
          public void onCaptureCompleted(
              @NonNull CameraCaptureSession session,
              @NonNull CaptureRequest request,
              @NonNull TotalCaptureResult result) {
            unlockAutoFocus();
          }
        };

    try {
      Log.i(TAG, "sending capture request");
      captureSession.capture(stillBuilder.build(), captureCallback, backgroundHandler);
    } catch (CameraAccessException e) {
      dartMessenger.error(flutterResult, "cameraAccess", e.getMessage(), null);
    }
  }

  @SuppressWarnings("deprecation")
  private Display getDefaultDisplay() {
    return activity.getWindowManager().getDefaultDisplay();
  }

  /** Starts a background thread and its {@link Handler}. */
  public void startBackgroundThread() {
    if (backgroundHandlerThread != null) {
      return;
    }

    backgroundHandlerThread = HandlerThreadFactory.create("CameraBackground");
    try {
      backgroundHandlerThread.start();
    } catch (IllegalThreadStateException e) {
      // Ignore exception in case the thread has already started.
    }
    backgroundHandler = HandlerFactory.create(backgroundHandlerThread.getLooper());
  }

  /** Stops the background thread and its {@link Handler}. */
  public void stopBackgroundThread() {
    if (backgroundHandlerThread != null) {
      backgroundHandlerThread.quitSafely();
    }
    backgroundHandlerThread = null;
    backgroundHandler = null;
  }

  /** Start capturing a picture, doing autofocus first. */
  private void runPictureAutoFocus() {
    Log.i(TAG, "runPictureAutoFocus");

    cameraCaptureCallback.setCameraState(CameraState.STATE_WAITING_FOCUS);
    lockAutoFocus();
  }

  private void lockAutoFocus() {
    Log.i(TAG, "lockAutoFocus");
    if (captureSession == null) {
      Log.i(TAG, "[unlockAutoFocus] captureSession null, returning");
      return;
    }

    // Trigger AF to start.
    previewRequestBuilder.set(
        CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_START);

    try {
      captureSession.capture(
          previewRequestBuilder.build(),
          createTriggerResetCallback(
              CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_IDLE),
          backgroundHandler);
    } catch (CameraAccessException e) {
      String message =
          (e.getMessage() == null)
              ? "CameraAccessException occurred while locking autofocus."
              : e.getMessage();
      dartMessenger.sendCameraErrorEvent(message);
    }
  }

  /** Cancel and reset auto focus state and refresh the preview session. */
  void unlockAutoFocus() {
    Log.i(TAG, "unlockAutoFocus");
    if (captureSession == null) {
      Log.i(TAG, "[unlockAutoFocus] captureSession null, returning");
      return;
    }
    try {
      // Cancel existing AF state.
      previewRequestBuilder.set(
          CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_CANCEL);
      captureSession.capture(previewRequestBuilder.build(), null, backgroundHandler);

      // Set AF state to idle again.
      previewRequestBuilder.set(
          CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_IDLE);

      captureSession.capture(previewRequestBuilder.build(), null, backgroundHandler);
    } catch (CameraAccessException e) {
      String message =
          (e.getMessage() == null)
              ? "CameraAccessException occurred while unlocking autofocus."
              : e.getMessage();
      dartMessenger.sendCameraErrorEvent(message);
      return;
    }

    refreshPreviewCaptureSession(
        null,
        (errorCode, errorMessage) ->
            dartMessenger.error(flutterResult, errorCode, errorMessage, null));
  }

  public void startVideoRecording(@Nullable EventChannel imageStreamChannel) {
    prepareRecording();

    if (imageStreamChannel != null) {
      setStreamHandler(imageStreamChannel);
    }
    initialCameraFacing = cameraProperties.getLensFacing();
    recordingVideo = true;
    try {
      startCapture(true, imageStreamChannel != null);
    } catch (CameraAccessException e) {
      recordingVideo = false;
      videoCaptureFile = null;
      throw new Messages.FlutterError("videoRecordingFailed", e.getMessage(), null);
    }
  }

  private void closeRenderer() {
    if (videoRenderer != null) {
      videoRenderer.close();
      videoRenderer = null;
    }
  }

  public String stopVideoRecording() {
    if (!recordingVideo) {
      return "";
    }
    // Re-create autofocus feature so it's using continuous capture focus mode now.
    cameraFeatures.setAutoFocus(
        cameraFeatureFactory.createAutoFocusFeature(cameraProperties, false));
    // Reset to non recording fps range (the default)
    cameraFeatures.setFpsRange(cameraFeatureFactory.createFpsRangeFeature(cameraProperties));

    recordingVideo = false;
    try {
      closeRenderer();
      captureSession.abortCaptures();
      mediaRecorder.stop();
    } catch (CameraAccessException | IllegalStateException e) {
      // Ignore exceptions and try to continue (changes are camera session already aborted capture).
    }
    mediaRecorder.reset();
    try {
      // Don't wait for start preview
      startPreview(null);
    } catch (CameraAccessException | IllegalStateException | InterruptedException e) {
      throw new Messages.FlutterError("videoRecordingFailed", e.getMessage(), null);
    }
    if (videoCaptureFile == null) {
      throw new Messages.FlutterError(
          "videoRecordingFailed",
          "stopVideoRecording was called but videoCaptureFile was null.",
          null);
    }
    String path = videoCaptureFile.getAbsolutePath();
    videoCaptureFile = null;
    return path;
  }

  public void pauseVideoRecording() {
    if (!recordingVideo) {
      return;
    }

    try {
      mediaRecorder.pause();
    } catch (IllegalStateException e) {
      throw new Messages.FlutterError("videoRecordingFailed", e.getMessage(), null);
    }
  }

  public void resumeVideoRecording() {
    if (!recordingVideo) {
      return;
    }

    try {
      mediaRecorder.resume();
    } catch (IllegalStateException e) {
      throw new Messages.FlutterError("videoRecordingFailed", e.getMessage(), null);
    }
  }

  /**
   * Method handler for setting new flash modes.
   *
   * @param result Flutter result.
   * @param newMode new mode.
   */
  public void setFlashMode(@NonNull final Messages.VoidResult result, @NonNull FlashMode newMode) {
    // Save the new flash mode setting.
    final FlashFeature flashFeature = cameraFeatures.getFlash();
    flashFeature.setValue(newMode);
    flashFeature.updateBuilder(previewRequestBuilder);

    refreshPreviewCaptureSession(
        result::success,
        (code, message) ->
            result.error(
                new Messages.FlutterError(
                    "setFlashModeFailed", "Could not set flash mode.", null)));
  }

  /**
   * Method handler for setting new exposure modes.
   *
   * @param result Flutter result.
   * @param newMode new mode.
   */
  public void setExposureMode(
      @NonNull final Messages.VoidResult result, @NonNull ExposureMode newMode) {
    final ExposureLockFeature exposureLockFeature = cameraFeatures.getExposureLock();
    exposureLockFeature.setValue(newMode);

    // If switching to auto mode, reset manual controls to allow exposure offset to work
    if (newMode == ExposureMode.auto) {
      // Reset manual exposure time and ISO to 0 when switching to auto mode
      if (manualExposureTimeFeature != null) {
        manualExposureTimeFeature.setValue(0);
      }
      if (manualIsoFeature != null) {
        manualIsoFeature.setValue(0);
      }
    }

    // Rebuild the capture request completely to ensure clean state
    updateBuilderSettings(previewRequestBuilder);

    refreshPreviewCaptureSession(
        result::success,
        (code, message) ->
            result.error(
                new Messages.FlutterError(
                    "setExposureModeFailed", "Could not set exposure mode.", null)));
  }

  /**
   * Sets new exposure point from dart.
   *
   * @param result Flutter result.
   * @param point The exposure point.
   */
  public void setExposurePoint(@NonNull final Messages.VoidResult result, @Nullable Point point) {
    final ExposurePointFeature exposurePointFeature = cameraFeatures.getExposurePoint();
    exposurePointFeature.setValue(point);
    exposurePointFeature.updateBuilder(previewRequestBuilder);

    refreshPreviewCaptureSession(
        result::success,
        (code, message) ->
            result.error(
                new Messages.FlutterError(
                    "setExposurePointFailed", "Could not set exposure point.", null)));
  }

  /** Return the max exposure offset value supported by the camera to dart. */
  public double getMaxExposureOffset() {
    return cameraFeatures.getExposureOffset().getMaxExposureOffset();
  }

  /** Return the min exposure offset value supported by the camera to dart. */
  public double getMinExposureOffset() {
    return cameraFeatures.getExposureOffset().getMinExposureOffset();
  }

  /** Return the exposure offset step size to dart. */
  public double getExposureOffsetStepSize() {
    return cameraFeatures.getExposureOffset().getExposureOffsetStepSize();
  }

  /**
   * Sets new focus mode from dart.
   *
   * @param newMode New mode.
   */
  public void setFocusMode(@NonNull FocusMode newMode) {
    final AutoFocusFeature autoFocusFeature = cameraFeatures.getAutoFocus();
    autoFocusFeature.setValue(newMode);
    autoFocusFeature.updateBuilder(previewRequestBuilder);

    /*
     * For focus mode an extra step of actually locking/unlocking the
     * focus has to be done, in order to ensure it goes into the correct state.
     */
    if (!pausedPreview) {
      switch (newMode) {
        case locked:
          // Perform a single focus trigger.
          if (captureSession == null) {
            Log.i(TAG, "[unlockAutoFocus] captureSession null, returning");
            return;
          }
          lockAutoFocus();

          // Set AF state to idle again.
          previewRequestBuilder.set(
              CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_IDLE);

          try {
            captureSession.setRepeatingRequest(
                previewRequestBuilder.build(), null, backgroundHandler);
          } catch (CameraAccessException e) {
            throw new Messages.FlutterError(
                "setFocusModeFailed", "Error setting focus mode: " + e.getMessage(), null);
          }
          break;
        case auto:
          // Cancel current AF trigger and set AF to idle again.
          unlockAutoFocus();
          break;
      }
    }
  }

  /**
   * Sets new focus point from dart.
   *
   * @param result Flutter result.
   * @param point the new coordinates.
   */
  public void setFocusPoint(@NonNull final Messages.VoidResult result, @Nullable Point point) {
    final FocusPointFeature focusPointFeature = cameraFeatures.getFocusPoint();
    focusPointFeature.setValue(point);
    focusPointFeature.updateBuilder(previewRequestBuilder);

    refreshPreviewCaptureSession(
        result::success,
        (code, message) ->
            result.error(
                new Messages.FlutterError(
                    "setFocusPointFailed", "Could not set focus point.", null)));

    this.setFocusMode(cameraFeatures.getAutoFocus().getValue());
  }

  /**
   * Sets a new exposure offset from dart. From dart the offset comes as a double, like +1.3 or
   * -1.3.
   *
   * @param result flutter result.
   * @param offset new value.
   */
  public void setExposureOffset(@NonNull final Messages.Result<Double> result, double offset) {
    Log.d(TAG, "setExposureOffset called with offset: " + offset);
    final ExposureOffsetFeature exposureOffsetFeature = cameraFeatures.getExposureOffset();
    exposureOffsetFeature.setValue(offset);
    Log.d(TAG, "ExposureOffsetFeature setValue complete, calling updateBuilder");
    exposureOffsetFeature.updateBuilder(previewRequestBuilder);

    refreshPreviewCaptureSession(
        () -> {
          Log.d(TAG, "setExposureOffset success, returning value: " + exposureOffsetFeature.getValue());
          result.success(exposureOffsetFeature.getValue());
        },
        (code, message) -> {
          Log.e(TAG, "setExposureOffset failed: " + message);
          result.error(
              new Messages.FlutterError(
                  "setExposureOffsetFailed", "Could not set exposure offset.", null));
        });
  }

  public float getMaxZoomLevel() {
    return cameraFeatures.getZoomLevel().getMaximumZoomLevel();
  }

  public float getMinZoomLevel() {
    return cameraFeatures.getZoomLevel().getMinimumZoomLevel();
  }

  /**
   * Sets manual focus distance from dart.
   *
   * @param result Flutter result.
   * @param distance new focus distance (0.0 to 1.0).
   */
  public void setManualFocusDistance(@NonNull final Messages.VoidResult result, double distance) {
    if (manualFocusDistanceFeature == null) {
      result.error(new Messages.FlutterError("notSupported", "Manual focus distance not supported on this device.", null));
      return;
    }
    
    if (!manualFocusDistanceFeature.checkIsSupported()) {
      result.error(new Messages.FlutterError("notSupported", "Manual focus distance not supported on this device.", null));
      return;
    }
    
    try {
      // Set the focus distance value
      manualFocusDistanceFeature.setValue(distance);
      
      // Rebuild the capture request with the new setting
      if (previewRequestBuilder != null) {
        updateBuilderSettings(previewRequestBuilder);
        if (captureSession != null) {
          captureSession.setRepeatingRequest(previewRequestBuilder.build(), null, backgroundHandler);
        }
      }
      
      result.success();
    } catch (Exception e) {
      result.error(new Messages.FlutterError("cameraException", "Failed to set manual focus distance: " + e.getMessage(), null));
    }
  }

  /** Return the min focus distance supported by the camera to dart. */
  public double getMinFocusDistance() {
    if (manualFocusDistanceFeature != null && manualFocusDistanceFeature.checkIsSupported()) {
      return manualFocusDistanceFeature.getMinFocusDistance();
    }
    return 0.0; // Default closest focus
  }

  /** Return the max focus distance supported by the camera to dart. */
  public double getMaxFocusDistance() {
    if (manualFocusDistanceFeature != null && manualFocusDistanceFeature.checkIsSupported()) {
      return manualFocusDistanceFeature.getMaxFocusDistance();
    }
    return 1.0; // Default infinity focus
  }

  /**
   * Sets manual exposure time from dart.
   *
   * @param result Flutter result.
   * @param exposureTime new exposure time in microseconds.
   */
  public void setManualExposureTime(@NonNull final Messages.VoidResult result, int exposureTime) {
    if (manualExposureTimeFeature == null) {
      result.error(new Messages.FlutterError("notSupported", "Manual exposure time not supported on this device.", null));
      return;
    }
    
    if (!manualExposureTimeFeature.checkIsSupported()) {
      result.error(new Messages.FlutterError("notSupported", "Manual exposure time not supported on this device.", null));
      return;
    }
    
    try {
      // Set the exposure time value
      manualExposureTimeFeature.setValue(exposureTime);
      
      // Rebuild the capture request with the new setting
      if (previewRequestBuilder != null) {
        updateBuilderSettings(previewRequestBuilder);
        if (captureSession != null) {
          captureSession.setRepeatingRequest(previewRequestBuilder.build(), null, backgroundHandler);
        }
      }
      
      result.success();
    } catch (Exception e) {
      result.error(new Messages.FlutterError("cameraException", "Failed to set manual exposure time: " + e.getMessage(), null));
    }
  }

  /** Return the min exposure time supported by the camera to dart. */
  public int getMinExposureTime() {
    if (manualExposureTimeFeature != null && manualExposureTimeFeature.checkIsSupported()) {
      return manualExposureTimeFeature.getMinExposureTime();
    }
    return 1000; // 1ms default fallback
  }

  /** Return the max exposure time supported by the camera to dart. */
  public int getMaxExposureTime() {
    if (manualExposureTimeFeature != null && manualExposureTimeFeature.checkIsSupported()) {
      return manualExposureTimeFeature.getMaxExposureTime();
    }
    return 1000000; // 1s default fallback
  }

  /**
   * Sets manual ISO from dart.
   *
   * @param result Flutter result.
   * @param iso new ISO value.
   */
  public void setManualIso(@NonNull final Messages.VoidResult result, int iso) {
    if (manualIsoFeature == null) {
      result.error(new Messages.FlutterError("notSupported", "Manual ISO not supported on this device.", null));
      return;
    }
    
    if (!manualIsoFeature.checkIsSupported()) {
      result.error(new Messages.FlutterError("notSupported", "Manual ISO not supported on this device.", null));
      return;
    }
    
    try {
      // Set the ISO value
      manualIsoFeature.setValue(iso);
      
      // Rebuild the capture request with the new setting
      if (previewRequestBuilder != null) {
        updateBuilderSettings(previewRequestBuilder);
        if (captureSession != null) {
          captureSession.setRepeatingRequest(previewRequestBuilder.build(), null, backgroundHandler);
        }
      }
      
      result.success();
    } catch (Exception e) {
      result.error(new Messages.FlutterError("cameraException", "Failed to set manual ISO: " + e.getMessage(), null));
    }
  }

  /** Return the min ISO supported by the camera to dart. */
  public int getMinIso() {
    if (manualIsoFeature != null && manualIsoFeature.checkIsSupported()) {
      return manualIsoFeature.getMinIso();
    }
    return 100; // Default minimum
  }

  /** Return the max ISO supported by the camera to dart. */
  public int getMaxIso() {
    if (manualIsoFeature != null && manualIsoFeature.checkIsSupported()) {
      return manualIsoFeature.getMaxIso();
    }
    return 3200; // Default maximum
  }

  /**
   * Method handler for setting white balance mode.
   *
   * @param result Flutter result.
   * @param mode new white balance mode.
   */
  public void setWhiteBalanceMode(@NonNull final Messages.VoidResult result, @NonNull io.flutter.plugins.camera.features.whitebalance.WhiteBalanceMode mode) {
    try {
      // Set the white balance mode in the camera features
      cameraFeatures.getWhiteBalance().setValue(mode);
      
      // Apply the appropriate Camera2 API settings based on the mode
      if (mode == io.flutter.plugins.camera.features.whitebalance.WhiteBalanceMode.auto) {
        // Restore auto white balance
        previewRequestBuilder.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_AUTO);
        previewRequestBuilder.set(CaptureRequest.COLOR_CORRECTION_MODE, CaptureRequest.COLOR_CORRECTION_MODE_FAST);
        
        // Clear any manual color correction gains that were set for color temperature
        previewRequestBuilder.set(CaptureRequest.COLOR_CORRECTION_GAINS, null);
        
        Log.d(TAG, "White balance set to AUTO mode");
      } else if (mode == io.flutter.plugins.camera.features.whitebalance.WhiteBalanceMode.locked) {
        // Manual white balance mode - this will be used when setting color temperature
        previewRequestBuilder.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_OFF);
        previewRequestBuilder.set(CaptureRequest.COLOR_CORRECTION_MODE, CaptureRequest.COLOR_CORRECTION_MODE_TRANSFORM_MATRIX);
        
        Log.d(TAG, "White balance set to LOCKED mode");
      }
      
      updateBuilderSettings(previewRequestBuilder);
      refreshPreviewCaptureSession(
          () -> {
            Log.d(TAG, "White balance mode set to " + mode + " successfully");
            result.success();
          },
          (errorCode, errorMessage) -> result.error(new Messages.FlutterError("setWhiteBalanceModeError", errorMessage, null))
      );
    } catch (Exception e) {
      result.error(new Messages.FlutterError("setWhiteBalanceModeError", e.getMessage(), null));
    }
  }

  /**
   * Method handler for setting color temperature.
   *
   * @param result Flutter result.
   * @param colorTemperature new color temperature value in Kelvin.
   */
  public void setColorTemperature(@NonNull final Messages.VoidResult result, int colorTemperature) {
    try {
      // First ensure white balance mode is set to locked to enable manual control
      cameraFeatures.getWhiteBalance().setValue(io.flutter.plugins.camera.features.whitebalance.WhiteBalanceMode.locked);
      
      // Convert Kelvin temperature to RGB gains using proven algorithm from Xamarin implementation
      float[] gains = convertKelvinToRgbGains(colorTemperature);
      
      // Apply the color temperature using Camera2 API
      previewRequestBuilder.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_OFF);
      previewRequestBuilder.set(CaptureRequest.COLOR_CORRECTION_MODE, CaptureRequest.COLOR_CORRECTION_MODE_TRANSFORM_MATRIX);
      
      // Create RggbChannelVector from the calculated gains
      android.hardware.camera2.params.RggbChannelVector rggbGains = 
          new android.hardware.camera2.params.RggbChannelVector(gains[0], gains[1], gains[2], gains[3]);
      previewRequestBuilder.set(CaptureRequest.COLOR_CORRECTION_GAINS, rggbGains);
      
      updateBuilderSettings(previewRequestBuilder);
      refreshPreviewCaptureSession(
          () -> {
            Log.d(TAG, "Color temperature set to " + colorTemperature + "K successfully");
            result.success();
          },
          (errorCode, errorMessage) -> result.error(new Messages.FlutterError("setColorTemperatureError", errorMessage, null))
      );
    } catch (Exception e) {
      result.error(new Messages.FlutterError("setColorTemperatureError", e.getMessage(), null));
    }
  }

  /**
   * Converts color temperature in Kelvin to RGB gains for Camera2 API.
   * Algorithm adapted from proven Xamarin implementation.
   * Note: Inverted to match iOS behavior where higher values = warmer colors
   * 
   * @param kelvin Color temperature in Kelvin (typically 2000-8000K)
   * @return float array with RGGB gains [red, green, green, blue]
   */
  private float[] convertKelvinToRgbGains(int kelvin) {
    // Invert the temperature to match iOS behavior: higher input = warmer colors
    // Map input range (2000-8000K) to inverted range (8000-2000K)
    int invertedKelvin = 10000 - kelvin;
    // Clamp to valid range
    invertedKelvin = Math.max(2000, Math.min(8000, invertedKelvin));
    
    float temperature = invertedKelvin / 100.0f;
    float red, green, blue;

    // Calculate red using the inverted temperature
    if (temperature <= 66) {
      red = 255;
    } else {
      red = temperature - 60;
      red = (float)(329.698727446 * Math.pow(red, -0.1332047592));
      red = Math.max(0, Math.min(255, red));
    }

    // Calculate green using the inverted temperature
    if (temperature <= 66) {
      green = temperature;
      green = (float)(99.4708025861 * Math.log(green) - 161.1195681661);
    } else {
      green = temperature - 60;
      green = (float)(288.1221695283 * Math.pow(green, -0.0755148492));
    }
    green = Math.max(0, Math.min(255, green));

    // Calculate blue using the inverted temperature
    if (temperature >= 66) {
      blue = 255;
    } else if (temperature <= 19) {
      blue = 0;
    } else {
      blue = temperature - 10;
      blue = (float)(138.5177312231 * Math.log(blue) - 305.0447927307);
      blue = Math.max(0, Math.min(255, blue));
    }

    // Convert to normalized gains (0-1 range) and create RGGB array
    // Note: RGGB format means Red, Green, Green, Blue (two green channels)
    return new float[] {
        (red / 255.0f) * 2.0f,    // Red gain
        (green / 255.0f),         // Green gain
        (green / 255.0f),         // Green gain (duplicate)
        (blue / 255.0f) * 2.0f    // Blue gain
    };
  }

  /** Return the min color temperature supported by the camera to dart. */
  public int getMinColorTemperature() {
    // Camera2 API doesn't expose color temperature ranges directly
    // We could potentially detect device capabilities by testing ColorCorrectionGains,
    // but that would require active camera session and is complex.
    
    // For now, use conservative range that works on most devices:
    // - Budget phones: ~2700K - 6500K  
    // - Flagship phones: ~2000K - 8000K
    // - Professional cameras: ~2000K - 10000K+
    
    // TODO: Implement dynamic range detection based on device capabilities
    return 2000;
  }

  /** Return the max color temperature supported by the camera to dart. */
  public int getMaxColorTemperature() {
    // Camera2 API doesn't expose color temperature ranges directly
    // Using conservative 8000K limit that should work on most Android devices
    // to avoid invalid ColorCorrectionGains that could cause capture failures
    
    // TODO: Implement dynamic range detection based on device capabilities  
    return 8000;
  }

  // Frame rate control methods
  public void setFrameRateRange(@NonNull final Messages.VoidResult result, @NonNull Messages.PlatformFrameRateRange frameRateRange) {
    try {
      // Use the existing FpsRangeFeature
      android.util.Range<Integer> range = new android.util.Range<>(
        frameRateRange.getMinFrameRate().intValue(),
        frameRateRange.getMaxFrameRate().intValue()
      );
      
      final io.flutter.plugins.camera.features.fpsrange.FpsRangeFeature fpsRangeFeature = 
        new io.flutter.plugins.camera.features.fpsrange.FpsRangeFeature(cameraProperties);
      fpsRangeFeature.setValue(range);
      cameraFeatures.setFpsRange(fpsRangeFeature);
      
      updateBuilderSettings(previewRequestBuilder);
      refreshPreviewCaptureSession(
        result::success,
        (code, message) -> result.error(new Messages.FlutterError("setFrameRateRangeFailed", message, null))
      );
    } catch (Exception e) {
      result.error(new Messages.FlutterError("setFrameRateRangeFailed", e.getMessage(), null));
    }
  }

  public Messages.PlatformFrameRateRange getFrameRateRange() {
    try {
      final io.flutter.plugins.camera.features.fpsrange.FpsRangeFeature fpsRangeFeature = cameraFeatures.getFpsRange();
      android.util.Range<Integer> range = fpsRangeFeature.getValue();
      
      Messages.PlatformFrameRateRange.Builder builder = new Messages.PlatformFrameRateRange.Builder();
      builder.setMinFrameRate(range.getLower().longValue());
      builder.setMaxFrameRate(range.getUpper().longValue());
      return builder.build();
    } catch (Exception e) {
      // Return default 30fps range on error
      Messages.PlatformFrameRateRange.Builder builder = new Messages.PlatformFrameRateRange.Builder();
      builder.setMinFrameRate(30L);
      builder.setMaxFrameRate(30L);
      return builder.build();
    }
  }

  public java.util.List<Messages.PlatformFrameRateRange> getSupportedFrameRateRanges() {
    try {
      final io.flutter.plugins.camera.features.fpsrange.FpsRangeFeature fpsRangeFeature = 
        new io.flutter.plugins.camera.features.fpsrange.FpsRangeFeature(cameraProperties);
      
      // Get available ranges from camera characteristics
      android.util.Range<Integer>[] availableRanges = cameraProperties.getControlAeAvailableTargetFpsRanges();
      java.util.List<Messages.PlatformFrameRateRange> ranges = new java.util.ArrayList<>();
      
      if (availableRanges != null) {
        for (android.util.Range<Integer> range : availableRanges) {
          Messages.PlatformFrameRateRange.Builder builder = new Messages.PlatformFrameRateRange.Builder();
          builder.setMinFrameRate(range.getLower().longValue());
          builder.setMaxFrameRate(range.getUpper().longValue());
          ranges.add(builder.build());
        }
      }
      
      // If no ranges found, provide default
      if (ranges.isEmpty()) {
        Messages.PlatformFrameRateRange.Builder builder = new Messages.PlatformFrameRateRange.Builder();
        builder.setMinFrameRate(30L);
        builder.setMaxFrameRate(30L);
        ranges.add(builder.build());
      }
      
      return ranges;
    } catch (Exception e) {
      // Return default on error
      java.util.List<Messages.PlatformFrameRateRange> ranges = new java.util.ArrayList<>();
      Messages.PlatformFrameRateRange.Builder builder = new Messages.PlatformFrameRateRange.Builder();
      builder.setMinFrameRate(30L);
      builder.setMaxFrameRate(30L);
      ranges.add(builder.build());
      return ranges;
    }
  }

  // Video stabilization methods
  public void setVideoStabilization(@NonNull final Messages.VoidResult result, @NonNull Boolean enabled) {
    try {
      // Check if video stabilization is supported
      int[] availableModes = cameraProperties.getAvailableVideoStabilizationModes();
      boolean isSupported = false;
      
      if (availableModes != null) {
        for (int mode : availableModes) {
          if (mode == android.hardware.camera2.CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON) {
            isSupported = true;
            break;
          }
        }
      }
      
      if (!isSupported && enabled) {
        result.error(new Messages.FlutterError("notSupported", "Video stabilization not supported on this device", null));
        return;
      }
      
      // Set the video stabilization mode
      int mode = enabled ? 
        android.hardware.camera2.CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON :
        android.hardware.camera2.CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_OFF;
      
      previewRequestBuilder.set(android.hardware.camera2.CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, mode);
      
      refreshPreviewCaptureSession(
        result::success,
        (code, message) -> result.error(new Messages.FlutterError("setVideoStabilizationFailed", message, null))
      );
    } catch (Exception e) {
      result.error(new Messages.FlutterError("setVideoStabilizationFailed", e.getMessage(), null));
    }
  }

  public Boolean isVideoStabilizationSupported() {
    try {
      int[] availableModes = cameraProperties.getAvailableVideoStabilizationModes();
      if (availableModes != null) {
        for (int mode : availableModes) {
          if (mode == android.hardware.camera2.CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON) {
            return true;
          }
        }
      }
      return false;
    } catch (Exception e) {
      return false;
    }
  }

  public Boolean isVideoStabilizationEnabled() {
    try {
      Integer currentMode = previewRequestBuilder.get(android.hardware.camera2.CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE);
      return currentMode != null && currentMode == android.hardware.camera2.CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON;
    } catch (Exception e) {
      return false;
    }
  }

  // Lens properties methods
  public Double getLensAperture() {
    try {
      Float aperture = cameraProperties.getLensInfoAvailableApertures();
      return aperture != null ? aperture.doubleValue() : 0.0;
    } catch (Exception e) {
      return 0.0;
    }
  }

  public Double getFocalLength() {
    try {
      float[] focalLengths = cameraProperties.getLensInfoAvailableFocalLengths();
      if (focalLengths != null && focalLengths.length > 0) {
        return (double) focalLengths[0];
      }
      return 0.0;
    } catch (Exception e) {
      return 0.0;
    }
  }

  // Torch level methods
  @SuppressWarnings("unchecked")
  public void setTorchLevel(@NonNull final Messages.VoidResult result, @NonNull Double level) {
    try {
      // Validate input range (should be 0.0 to getMaxTorchLevel())
      double maxLevel = getMaxTorchLevel();
      if (level < 0.0 || level > maxLevel) {
        result.error(new Messages.FlutterError("invalidLevel", 
          "Torch level must be between 0.0 and " + maxLevel, null));
        return;
      }
      
      // For now, implement as simple on/off torch control
      // Most Android devices don't support variable torch levels even on API 33+
      if (level <= 0.0) {
        // Turn torch off
        previewRequestBuilder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_OFF);
        previewRequestBuilder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON);
      } else {
        // Turn torch on (any level > 0.0 turns torch to full)
        previewRequestBuilder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_TORCH);
        previewRequestBuilder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON);
      }
      
      refreshPreviewCaptureSession(
        result::success,
        (code, message) -> result.error(new Messages.FlutterError("setTorchLevelFailed", message, null))
      );
      
    } catch (Exception e) {
      result.error(new Messages.FlutterError("setTorchLevelFailed", e.getMessage(), null));
    }
  }

  @SuppressWarnings("unchecked")
  public Double getTorchLevel() {
    try {
      // Since we're implementing simple on/off torch control,
      // return 0.0 for off, max level for on
      Integer flashMode = previewRequestBuilder.get(CaptureRequest.FLASH_MODE);
      if (flashMode != null && flashMode == CaptureRequest.FLASH_MODE_TORCH) {
        return getMaxTorchLevel();
      }
      return 0.0;
    } catch (Exception e) {
      return 0.0;
    }
  }

  public Boolean isTorchLevelSupported() {
    // For now, return true for all devices that support basic torch functionality
    // Even though we're implementing on/off only, we report as "supported" to provide
    // a consistent interface with iOS
    try {
      Boolean flashAvailable = cameraProperties.getFlashInfoAvailable();
      return flashAvailable != null && flashAvailable;
    } catch (Exception e) {
      return false;
    }
  }

  public Double getMaxTorchLevel() {
    try {
      // Since we're implementing simple on/off torch control,
      // return 1.0 as the maximum level to match iOS behavior
      Boolean flashAvailable = cameraProperties.getFlashInfoAvailable();
      if (flashAvailable != null && flashAvailable) {
        return 1.0;
      }
      return 0.0;
    } catch (Exception e) {
      return 1.0; // Default fallback
    }
  }

  // Color effect methods
  public void setColorEffect(@NonNull final Messages.VoidResult result, @NonNull Messages.PlatformColorEffect colorEffect) {
    try {
      int effectMode;
      switch (colorEffect) {
        case NONE:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_OFF;
          break;
        case MONO:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_MONO;
          break;
        case NEGATIVE:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_NEGATIVE;
          break;
        case SEPIA:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_SEPIA;
          break;
        case POSTERIZE:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_POSTERIZE;
          break;
        case AQUA:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_AQUA;
          break;
        default:
          effectMode = android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_OFF;
          break;
      }
      
      // Check if the effect is supported
      int[] availableEffects = cameraProperties.getAvailableEffects();
      boolean isSupported = false;
      
      if (availableEffects != null) {
        for (int effect : availableEffects) {
          if (effect == effectMode) {
            isSupported = true;
            break;
          }
        }
      }
      
      if (!isSupported && colorEffect != Messages.PlatformColorEffect.NONE) {
        result.error(new Messages.FlutterError("notSupported", 
          "Color effect " + colorEffect + " not supported on this device", null));
        return;
      }
      
      previewRequestBuilder.set(android.hardware.camera2.CaptureRequest.CONTROL_EFFECT_MODE, effectMode);
      
      refreshPreviewCaptureSession(
        result::success,
        (code, message) -> result.error(new Messages.FlutterError("setColorEffectFailed", message, null))
      );
    } catch (Exception e) {
      result.error(new Messages.FlutterError("setColorEffectFailed", e.getMessage(), null));
    }
  }

  public Messages.PlatformColorEffect getColorEffect() {
    try {
      Integer currentEffect = previewRequestBuilder.get(android.hardware.camera2.CaptureRequest.CONTROL_EFFECT_MODE);
      if (currentEffect == null) {
        return Messages.PlatformColorEffect.NONE;
      }
      
      switch (currentEffect) {
        case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_MONO:
          return Messages.PlatformColorEffect.MONO;
        case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_NEGATIVE:
          return Messages.PlatformColorEffect.NEGATIVE;
        case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_SEPIA:
          return Messages.PlatformColorEffect.SEPIA;
        case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_POSTERIZE:
          return Messages.PlatformColorEffect.POSTERIZE;
        case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_AQUA:
          return Messages.PlatformColorEffect.AQUA;
        default:
          return Messages.PlatformColorEffect.NONE;
      }
    } catch (Exception e) {
      return Messages.PlatformColorEffect.NONE;
    }
  }

  public java.util.List<Messages.PlatformColorEffect> getSupportedColorEffects() {
    try {
      int[] availableEffects = cameraProperties.getAvailableEffects();
      java.util.List<Messages.PlatformColorEffect> effects = new java.util.ArrayList<>();
      
      if (availableEffects != null) {
        for (int effect : availableEffects) {
          switch (effect) {
            case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_OFF:
              effects.add(Messages.PlatformColorEffect.NONE);
              break;
            case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_MONO:
              effects.add(Messages.PlatformColorEffect.MONO);
              break;
            case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_NEGATIVE:
              effects.add(Messages.PlatformColorEffect.NEGATIVE);
              break;
            case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_SEPIA:
              effects.add(Messages.PlatformColorEffect.SEPIA);
              break;
            case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_POSTERIZE:
              effects.add(Messages.PlatformColorEffect.POSTERIZE);
              break;
            case android.hardware.camera2.CameraMetadata.CONTROL_EFFECT_MODE_AQUA:
              effects.add(Messages.PlatformColorEffect.AQUA);
              break;
          }
        }
      }
      
      // Always ensure NONE is available
      if (effects.isEmpty() || !effects.contains(Messages.PlatformColorEffect.NONE)) {
        effects.add(0, Messages.PlatformColorEffect.NONE);
      }
      
      return effects;
    } catch (Exception e) {
      java.util.List<Messages.PlatformColorEffect> effects = new java.util.ArrayList<>();
      effects.add(Messages.PlatformColorEffect.NONE);
      return effects;
    }
  }

  /** Shortcut to get current recording profile. Legacy method provides support for SDK < 31. */
  CamcorderProfile getRecordingProfileLegacy() {
    return cameraFeatures.getResolution().getRecordingProfileLegacy();
  }

  EncoderProfiles getRecordingProfile() {
    return cameraFeatures.getResolution().getRecordingProfile();
  }

  /** Shortut to get deviceOrientationListener. */
  DeviceOrientationManager getDeviceOrientationManager() {
    return cameraFeatures.getSensorOrientation().getDeviceOrientationManager();
  }

  /**
   * Sets zoom level from dart.
   *
   * @param result Flutter result.
   * @param zoom new value.
   */
  public void setZoomLevel(@NonNull final Messages.VoidResult result, float zoom) {
    final ZoomLevelFeature zoomLevel = cameraFeatures.getZoomLevel();
    float maxZoom = zoomLevel.getMaximumZoomLevel();
    float minZoom = zoomLevel.getMinimumZoomLevel();

    if (zoom > maxZoom || zoom < minZoom) {
      String errorMessage =
          String.format(
              Locale.ENGLISH,
              "Zoom level out of bounds (zoom level should be between %f and %f).",
              minZoom,
              maxZoom);
      result.error(new Messages.FlutterError("ZOOM_ERROR", errorMessage, null));
      return;
    }

    zoomLevel.setValue(zoom);
    zoomLevel.updateBuilder(previewRequestBuilder);

    refreshPreviewCaptureSession(
        result::success,
        (code, message) ->
            result.error(
                new Messages.FlutterError(
                    "setZoomLevelFailed", "Could not set zoom level.", null)));
  }

  /**
   * Lock capture orientation from dart.
   *
   * @param orientation new orientation.
   */
  public void lockCaptureOrientation(PlatformChannel.DeviceOrientation orientation) {
    cameraFeatures.getSensorOrientation().lockCaptureOrientation(orientation);
  }

  /** Unlock capture orientation from dart. */
  public void unlockCaptureOrientation() {
    cameraFeatures.getSensorOrientation().unlockCaptureOrientation();
  }

  /** Pause the preview from dart. */
  public void pausePreview() throws CameraAccessException {
    if (!this.pausedPreview) {
      this.pausedPreview = true;

      if (this.captureSession != null) {
        this.captureSession.stopRepeating();
      }
    }
  }

  /** Resume the preview from dart. */
  public void resumePreview() {
    this.pausedPreview = false;
    this.refreshPreviewCaptureSession(
        null, (code, message) -> dartMessenger.sendCameraErrorEvent(message));
  }

  public void startPreview(@Nullable Runnable onSuccessCallback)
      throws CameraAccessException, InterruptedException {
    // If recording is already in progress, the camera is being flipped, so send it through the
    // VideoRenderer to keep the correct orientation.
    if (recordingVideo) {
      startPreviewWithVideoRendererStream(onSuccessCallback);
    } else {
      startRegularPreview(onSuccessCallback);
    }
  }

  private void startRegularPreview(@Nullable Runnable onSuccessCallback)
      throws CameraAccessException {
    if (pictureImageReader == null || pictureImageReader.getSurface() == null) {
      // noop
      if (onSuccessCallback != null) {
        onSuccessCallback.run();
      }
      return;
    }

    Log.i(TAG, "startPreview");
    createCaptureSession(
        CameraDevice.TEMPLATE_PREVIEW, onSuccessCallback, pictureImageReader.getSurface());
  }

  private void startPreviewWithVideoRendererStream(@Nullable Runnable onSuccessCallback)
      throws CameraAccessException, InterruptedException {
    if (videoRenderer == null) {
      // noop
      if (onSuccessCallback != null) {
        onSuccessCallback.run();
      }
      return;
    }

    // get rotation for rendered video
    final PlatformChannel.DeviceOrientation lockedOrientation =
        cameraFeatures.getSensorOrientation().getLockedCaptureOrientation();
    DeviceOrientationManager orientationManager =
        cameraFeatures.getSensorOrientation().getDeviceOrientationManager();

    int rotation = 0;
    if (orientationManager != null) {
      rotation =
          lockedOrientation == null
              ? orientationManager.getVideoOrientation()
              : orientationManager.getVideoOrientation(lockedOrientation);
    }

    if (cameraProperties.getLensFacing() != initialCameraFacing) {

      // If the new camera is facing the opposite way than the initial recording,
      // the rotation should be flipped 180 degrees.
      rotation = (rotation + 180) % 360;
    }
    videoRenderer.setRotation(rotation);

    createCaptureSession(
        CameraDevice.TEMPLATE_RECORD, onSuccessCallback, videoRenderer.getInputSurface());
  }

  public void startPreviewWithImageStream(EventChannel imageStreamChannel)
      throws CameraAccessException {
    setStreamHandler(imageStreamChannel);

    startCapture(false, true);
    Log.i(TAG, "startPreviewWithImageStream");
  }

  /**
   * This a callback object for the {@link ImageReader}. "onImageAvailable" will be called when a
   * still image is ready to be saved.
   */
  @Override
  public void onImageAvailable(ImageReader reader) {
    Log.i(TAG, "onImageAvailable");

    // Use acquireNextImage since image reader is only for one image.
    Image image = reader.acquireNextImage();
    if (image == null) {
      return;
    }

    backgroundHandler.post(
        new ImageSaver(
            image,
            captureFile,
            new ImageSaver.Callback() {
              @Override
              public void onComplete(@NonNull String absolutePath) {
                dartMessenger.finish(flutterResult, absolutePath);
              }

              @Override
              public void onError(@NonNull String errorCode, @NonNull String errorMessage) {
                dartMessenger.error(flutterResult, errorCode, errorMessage, null);
              }
            }));
    cameraCaptureCallback.setCameraState(CameraState.STATE_PREVIEW);
  }

  @VisibleForTesting
  void prepareRecording() {
    final File outputDir = applicationContext.getCacheDir();
    try {
      videoCaptureFile = File.createTempFile("REC", ".mp4", outputDir);
    } catch (IOException | SecurityException e) {
      throw new Messages.FlutterError("cannotCreateFile", e.getMessage(), null);
    }
    try {
      prepareMediaRecorder(videoCaptureFile.getAbsolutePath());
    } catch (IOException e) {
      recordingVideo = false;
      videoCaptureFile = null;
      throw new Messages.FlutterError("videoRecordingFailed", e.getMessage(), null);
    }
    // Re-create autofocus feature so it's using video focus mode now.
    cameraFeatures.setAutoFocus(
        cameraFeatureFactory.createAutoFocusFeature(cameraProperties, true));
    // Update camera features with the desired fps range
    setFpsCameraFeatureForRecording(cameraProperties);
  }

  private void setStreamHandler(EventChannel imageStreamChannel) {
    imageStreamChannel.setStreamHandler(
        new EventChannel.StreamHandler() {
          @Override
          public void onListen(Object o, EventChannel.EventSink imageStreamSink) {
            setImageStreamImageAvailableListener(imageStreamSink);
          }

          @Override
          public void onCancel(Object o) {
            if (imageStreamReader == null) {
              return;
            }

            imageStreamReader.removeListener(backgroundHandler);
          }
        });
  }

  void setImageStreamImageAvailableListener(final EventChannel.EventSink imageStreamSink) {
    if (imageStreamReader == null) {
      return;
    }

    imageStreamReader.subscribeListener(this.captureProps, imageStreamSink, backgroundHandler);
  }

  void closeCaptureSession() {
    if (captureSession != null) {
      Log.i(TAG, "closeCaptureSession");

      captureSession.close();
      captureSession = null;
    }
  }

  public void close() {
    Log.i(TAG, "close");

    stopAndReleaseCamera();

    if (pictureImageReader != null) {
      pictureImageReader.close();
      pictureImageReader = null;
    }
    if (imageStreamReader != null) {
      imageStreamReader.close();
      imageStreamReader = null;
    }
    if (mediaRecorder != null) {
      mediaRecorder.reset();
      mediaRecorder.release();
      mediaRecorder = null;
    }

    stopBackgroundThread();
  }

  private void stopAndReleaseCamera() {
    if (cameraDevice != null) {
      final CountDownLatch closed = deviceClosed;
      cameraDevice.close();
      cameraDevice = null;

      // Closing the CameraDevice without closing the CameraCaptureSession is recommended
      // for quickly closing the camera:
      // https://developer.android.com/reference/android/hardware/camera2/CameraCaptureSession#close()
      captureSession = null;

      // The framework dispatches the device's onClosed on this camera's background thread, from its
      // own worker. Stop that thread before the callback arrives and the framework posts to a dead
      // looper — logged as "Handler ... sending message to a Handler on a dead thread" — and the
      // plugin's own onClosed never runs, so the capture session is left unclosed and Dart is never
      // told the camera is closing. The close is asynchronous, so wait for the callback.
      awaitDeviceClosed(closed);
    } else {
      closeCaptureSession();
    }
  }

  /** Waits briefly for the asynchronous {@link CameraDevice.StateCallback#onClosed} to arrive. */
  private void awaitDeviceClosed(@Nullable CountDownLatch closed) {
    if (closed == null) {
      return;
    }
    try {
      if (!closed.await(DEVICE_CLOSE_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
        Log.w(TAG, "camera device did not report onClosed within " + DEVICE_CLOSE_TIMEOUT_MS + "ms");
      }
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    }
  }

  private void prepareVideoRenderer() {
    if (videoRenderer != null) return;
    final ResolutionFeature resolutionFeature = cameraFeatures.getResolution();

    // handle videoRenderer errors
    Thread.UncaughtExceptionHandler videoRendererUncaughtExceptionHandler =
        new Thread.UncaughtExceptionHandler() {
          @Override
          public void uncaughtException(Thread thread, Throwable ex) {
            dartMessenger.sendCameraErrorEvent(
                "Failed to process frames after camera was flipped.");
          }
        };

    videoRenderer =
        new VideoRenderer(
            mediaRecorder.getSurface(),
            resolutionFeature.getCaptureSize().getWidth(),
            resolutionFeature.getCaptureSize().getHeight(),
            videoRendererUncaughtExceptionHandler);
  }

  public void setDescriptionWhileRecording(CameraProperties properties) {

    if (!recordingVideo) {
      throw new Messages.FlutterError(
          "setDescriptionWhileRecordingFailed", "Device was not recording", null);
    }

    // See VideoRenderer.java; support for this EGL extension is required to switch camera while
    // recording.
    if (!SdkCapabilityChecker.supportsEglRecordableAndroid()) {
      throw new Messages.FlutterError(
          "setDescriptionWhileRecordingFailed",
          "Device does not support switching the camera while recording",
          null);
    }

    stopAndReleaseCamera();
    prepareVideoRenderer();
    cameraProperties = properties;
    cameraFeatures =
        CameraFeatures.init(
            cameraFeatureFactory,
            cameraProperties,
            activity,
            dartMessenger,
            videoCaptureSettings.resolutionPreset);
    cameraFeatures.setAutoFocus(
        cameraFeatureFactory.createAutoFocusFeature(cameraProperties, true));
    setFpsCameraFeatureForRecording(cameraProperties);
    try {
      open(imageFormatGroup);
    } catch (CameraAccessException e) {
      throw new Messages.FlutterError("setDescriptionWhileRecordingFailed", e.getMessage(), null);
    }
  }

  /**
   * Sets the JPEG compression quality for still image capture.
   *
   * @param quality JPEG quality value between 1 and 100.
   */
  public void setJpegImageQuality(@NonNull Long quality) {
    JpegQualityFeature jpegQualityFeature = cameraFeatures.getJpegQuality();
    if (jpegQualityFeature == null) {
      jpegQualityFeature = cameraFeatureFactory.createJpegQualityFeature(cameraProperties);
      cameraFeatures.setJpegQuality(jpegQualityFeature);
    }
    jpegQualityFeature.setValue(quality.intValue());
  }

  public void dispose() {
    Log.i(TAG, "dispose");

    close();
    flutterTexture.release();
    getDeviceOrientationManager().stop();
  }

  /** Factory class that assists in creating a {@link HandlerThread} instance. */
  static class HandlerThreadFactory {
    /**
     * Creates a new instance of the {@link HandlerThread} class.
     *
     * <p>This method is visible for testing purposes only and should never be used outside this *
     * class.
     *
     * @param name to give to the HandlerThread.
     * @return new instance of the {@link HandlerThread} class.
     */
    @VisibleForTesting
    public static HandlerThread create(String name) {
      return new HandlerThread(name);
    }
  }

  /** Factory class that assists in creating a {@link Handler} instance. */
  static class HandlerFactory {
    /**
     * Creates a new instance of the {@link Handler} class.
     *
     * <p>This method is visible for testing purposes only and should never be used outside this *
     * class.
     *
     * @param looper to give to the Handler.
     * @return new instance of the {@link Handler} class.
     */
    @VisibleForTesting
    public static Handler create(Looper looper) {
      return new Handler(looper);
    }
  }
}
