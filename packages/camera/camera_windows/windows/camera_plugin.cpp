// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "camera_plugin.h"

#include <flutter/flutter_view.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <mfapi.h>
#include <mfidl.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <windows.h>

#include <cassert>
#include <iostream>
#include <chrono>
#include <memory>
#include <optional>
#include <utility>

#include "capture_device_info.h"
#include "com_heap_ptr.h"
#include "messages.g.h"
#include "string_utils.h"

namespace camera_windows {
using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

const std::string kPictureCaptureExtension = "jpeg";
const std::string kVideoCaptureExtension = "mp4";

// Builds CaptureDeviceInfo object from given device holding device name and id.
std::unique_ptr<CaptureDeviceInfo> GetDeviceInfo(IMFActivate* device) {
  assert(device);
  auto device_info = std::make_unique<CaptureDeviceInfo>();
  ComHeapPtr<wchar_t> name;
  UINT32 name_size;

  HRESULT hr = device->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME,
                                          &name, &name_size);
  if (FAILED(hr)) {
    return device_info;
  }

  ComHeapPtr<wchar_t> id;
  UINT32 id_size;
  hr = device->GetAllocatedString(
      MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &id, &id_size);

  if (FAILED(hr)) {
    return device_info;
  }

  device_info->SetDisplayName(Utf8FromUtf16(std::wstring(name, name_size)));
  device_info->SetDeviceID(Utf8FromUtf16(std::wstring(id, id_size)));
  return device_info;
}

// Builds datetime string from current time.
// Used as part of the filenames for captured pictures and videos.
std::string GetCurrentTimeString() {
  std::chrono::system_clock::duration now =
      std::chrono::system_clock::now().time_since_epoch();

  auto s = std::chrono::duration_cast<std::chrono::seconds>(now).count();
  auto ms =
      std::chrono::duration_cast<std::chrono::milliseconds>(now).count() % 1000;

  struct tm newtime;
  localtime_s(&newtime, &s);

  std::string time_start = "";
  time_start.resize(80);
  size_t len =
      strftime(&time_start[0], time_start.size(), "%Y_%m%d_%H%M%S_", &newtime);
  if (len > 0) {
    time_start.resize(len);
  }

  // Add milliseconds to make sure the filename is unique
  return time_start + std::to_string(ms);
}

// Builds file path for picture capture in the given directory.
std::string GetFilePathForPicture(const std::string& directory) {
  return directory + "PhotoCapture_" + GetCurrentTimeString() + "." +
         kPictureCaptureExtension;
}

// Builds file path for video capture in the given directory.
std::string GetFilePathForVideo(const std::string& directory) {
  return directory + "VideoCapture_" + GetCurrentTimeString() + "." +
         kVideoCaptureExtension;
}
}  // namespace

// static
namespace {

// The switches a developer build may flip, on a channel of their own: they are
// not part of the camera API, and none of them is reachable from a normal run of
// the app.
constexpr char kDeveloperChannel[] =
    "plugins.flutter.io/camera_windows/developer";

// Channel handlers are unregistered when the channel goes away, and the
// registrar keeps nothing for us, so the one live channel is held here.
std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
    developer_channel;

void HandleDeveloperCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "setGpuPreviewTexture") {
    const bool* enabled = std::get_if<bool>(call.arguments());
    if (enabled == nullptr) {
      result->Error("bad-arguments", "setGpuPreviewTexture expects a bool");
      return;
    }
    TextureHandler::SetGpuTextureEnabled(*enabled);
    result->Success();
    return;
  }
  if (call.method_name() == "gpuPreviewTexture") {
    result->Success(
        flutter::EncodableValue(TextureHandler::GpuTextureEnabled()));
    return;
  }
  result->NotImplemented();
}

}  // namespace

void CameraPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  std::unique_ptr<CameraPlugin> plugin = std::make_unique<CameraPlugin>(
      registrar->texture_registrar(), registrar->messenger());
  plugin->RegisterPlatformThreadDispatcher(registrar);

  CameraApi::SetUp(registrar->messenger(), plugin.get());

  developer_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), kDeveloperChannel,
          &flutter::StandardMethodCodec::GetInstance());
  developer_channel->SetMethodCallHandler(&HandleDeveloperCall);

  registrar->AddPlugin(std::move(plugin));
}

namespace {
// Identifies this plugin's posts to the platform thread. It sits in the range
// Windows reserves for an application's own messages.
constexpr UINT kPlatformTaskMessage = WM_APP + 0x4A;
}  // namespace

CameraPlugin::CameraPlugin(flutter::TextureRegistrar* texture_registrar,
                           flutter::BinaryMessenger* messenger)
    : CameraPlugin(texture_registrar,
                   messenger,
                   std::make_unique<CameraFactoryImpl>()) {}

CameraPlugin::CameraPlugin(flutter::TextureRegistrar* texture_registrar,
                           flutter::BinaryMessenger* messenger,
                           std::unique_ptr<CameraFactory> camera_factory)
    : texture_registrar_(texture_registrar),
      messenger_(messenger),
      camera_factory_(std::move(camera_factory)) {
  image_stream_handler_ = std::make_unique<ImageStreamHandler>(
      messenger_, [this](std::function<void()> task) {
        return PostToPlatformThread(std::move(task));
      });
  image_stream_handler_->SetStateChangeCallback(
      [this](int64_t camera_id, bool running) {
        OnImageStreamStateChange(camera_id, running);
      });
  image_stream_handler_->SetStatusCallback(
      [this]() { return BuildImageStreamStatus(); });
}

CameraPlugin::~CameraPlugin() {
  // Order matters: the handler must be gone before the tasks that would use it
  // can run, and the delegate must be gone before the window can dispatch to
  // them.
  Shutdown();
  if (registrar_ != nullptr && window_proc_delegate_id_ >= 0) {
    registrar_->UnregisterTopLevelWindowProcDelegate(
        window_proc_delegate_id_);
    window_proc_delegate_id_ = -1;
  }
  {
    const std::lock_guard<std::mutex> lock(platform_tasks_mutex_);
    platform_tasks_.clear();
  }
}

void CameraPlugin::Shutdown() {
  if (shutting_down_.exchange(true)) return;
  // Unregister channels before engine destruction: its messenger teardown can
  // hold the same callback lock required by SetMessageHandler(nullptr).
  cameras_.clear();
  image_stream_handler_.reset();
  const std::lock_guard<std::mutex> lock(platform_tasks_mutex_);
  platform_tasks_.clear();
}

void CameraPlugin::RegisterPlatformThreadDispatcher(
    flutter::PluginRegistrarWindows* registrar) {
  registrar_ = registrar;
  // The window is looked up per post rather than remembered here: plugins are
  // registered *before* the runner parents the Flutter view under its own
  // window, so at registration time the view is still its own root and the
  // "top-level window" of this moment is the view — a window whose messages
  // never reach the registrar's delegate. Every frame was posted to it and
  // dropped, which is what "frames copied 1, frames sent 0" was saying.
  if (TopLevelWindow() == nullptr) {
    return;
  }
  window_proc_delegate_id_ = registrar->RegisterTopLevelWindowProcDelegate(
      [this](HWND hwnd, UINT message, WPARAM wparam,
             LPARAM lparam) -> std::optional<LRESULT> {
        if (message == WM_DESTROY && hwnd == TopLevelWindow()) {
          Shutdown();
          return std::nullopt;
        }
        if (message != kPlatformTaskMessage) {
          return std::nullopt;
        }
        std::vector<std::function<void()>> tasks;
        {
          const std::lock_guard<std::mutex> lock(platform_tasks_mutex_);
          tasks.swap(platform_tasks_);
        }
        for (auto& task : tasks) {
          task();
        }
        // The message is this plugin's own, so it is not swallowed: other
        // delegates are welcome to ignore it too.
        return std::nullopt;
      });
}

HWND CameraPlugin::TopLevelWindow() const {
  if (registrar_ == nullptr) {
    return nullptr;
  }
  flutter::FlutterView* view = registrar_->GetView();
  HWND view_window = view == nullptr ? nullptr : view->GetNativeWindow();
  if (view_window == nullptr) {
    return nullptr;
  }
  // The delegate is registered for the top-level window, and the view is a
  // child of it once the runner has set it as the window's content.
  HWND root = ::GetAncestor(view_window, GA_ROOT);
  return root == nullptr ? view_window : root;
}

bool CameraPlugin::PostToPlatformThread(std::function<void()> task) {
  if (shutting_down_) return false;
  HWND window = TopLevelWindow();
  if (window == nullptr) {
    // No window to post to, which only happens in tests: run the task where it
    // was asked for so the behaviour stays observable.
    task();
    return true;
  }
  {
    const std::lock_guard<std::mutex> lock(platform_tasks_mutex_);
    if (shutting_down_) return false;
    platform_tasks_.push_back(std::move(task));
  }
  if (!::PostMessage(window, kPlatformTaskMessage, 0, 0)) {
    // The message could not be delivered, so nothing will drain the queue and
    // the caller must not wait for a result that is never coming.
    const std::lock_guard<std::mutex> lock(platform_tasks_mutex_);
    platform_tasks_.pop_back();
    return false;
  }
  return true;
}

flutter::EncodableMap CameraPlugin::BuildImageStreamStatus() {
  int32_t attached = 0;
  for (auto& camera : cameras_) {
    CaptureController* controller = camera->GetCaptureController();
    if (controller != nullptr && controller->HasImageStreamSink()) {
      attached++;
    }
  }
  // The camera list and the attachment, because a stream with no frames is
  // either "no camera was ever created" or "no sink was ever attached", and the
  // two look the same from outside.
  std::string state;
  for (auto& camera : cameras_) {
    if (camera->HasCameraId(1) || cameras_.size() == 1) {
      CaptureController* controller = camera->GetCaptureController();
      if (controller != nullptr) state = controller->DescribeState();
    }
  }
  std::cerr << "camera_windows: status — " << cameras_.size()
            << " cameras, " << attached << " with an image stream sink, "
            << state << "\n";
  flutter::EncodableMap status;
  status[flutter::EncodableValue("state")] = flutter::EncodableValue(state);
  status[flutter::EncodableValue("cameras")] =
      flutter::EncodableValue(static_cast<int32_t>(cameras_.size()));
  status[flutter::EncodableValue("sinks")] = flutter::EncodableValue(attached);
  if (image_stream_handler_ != nullptr) {
    status[flutter::EncodableValue("posted")] = flutter::EncodableValue(
        static_cast<int32_t>(image_stream_handler_->PostedTasks()));
    status[flutter::EncodableValue("drained")] = flutter::EncodableValue(
        static_cast<int32_t>(image_stream_handler_->DrainedTasks()));
  }
  return status;
}

void CameraPlugin::OnImageStreamStateChange(int64_t camera_id, bool running) {
  Camera* target = nullptr;
  for (auto& camera : cameras_) {
    if (camera->HasCameraId(camera_id)) {
      target = camera.get();
      break;
    }
  }
  // An id that matches nothing used to leave every sink detached and the caller
  // waiting for frames that could never arrive. Falling back to the only camera
  // turns a mismatch into a stream, and there is nothing ambiguous to pick.
  if (running && target == nullptr && cameras_.size() == 1) {
    target = cameras_.front().get();
    std::cerr << "camera_windows: image stream for camera " << camera_id
              << " not found; streaming the only camera instead" << std::endl;
  }

  for (auto& camera : cameras_) {
    CaptureController* controller = camera->GetCaptureController();
    if (controller == nullptr) {
      continue;
    }
    // One stream at a time: starting one clears every other sink, so a camera
    // that is disposed or replaced cannot leave a sink pointing at frames that
    // belong to a different device.
    if (running && camera.get() == target) {
      controller->SetImageStreamSink(image_stream_handler_.get());
    } else {
      controller->SetImageStreamSink(nullptr);
    }
  }
}

Camera* CameraPlugin::GetCameraByDeviceId(std::string& device_id) {
  for (auto it = begin(cameras_); it != end(cameras_); ++it) {
    if ((*it)->HasDeviceId(device_id)) {
      return it->get();
    }
  }
  return nullptr;
}

Camera* CameraPlugin::GetCameraByCameraId(int64_t camera_id) {
  for (auto it = begin(cameras_); it != end(cameras_); ++it) {
    if ((*it)->HasCameraId(camera_id)) {
      return it->get();
    }
  }
  return nullptr;
}

void CameraPlugin::DisposeCameraByCameraId(int64_t camera_id) {
  for (auto it = begin(cameras_); it != end(cameras_); ++it) {
    if ((*it)->HasCameraId(camera_id)) {
      cameras_.erase(it);
      return;
    }
  }
}

ErrorOr<flutter::EncodableList> CameraPlugin::GetAvailableCameras() {
  // Enumerate devices.
  ComHeapPtr<IMFActivate*> devices;
  UINT32 count = 0;
  if (!this->EnumerateVideoCaptureDeviceSources(&devices, &count)) {
    // No need to free devices here, since allocation failed.
    return FlutterError("System error", "Failed to get available cameras");
  }

  // Format found devices to the response.
  EncodableList devices_list;
  for (UINT32 i = 0; i < count; ++i) {
    auto device_info = GetDeviceInfo(devices[i]);
    auto deviceName = device_info->GetUniqueDeviceName();

    devices_list.push_back(EncodableValue(deviceName));
  }

  return devices_list;
}

bool CameraPlugin::EnumerateVideoCaptureDeviceSources(IMFActivate*** devices,
                                                      UINT32* count) {
  return CaptureControllerImpl::EnumerateVideoCaptureDeviceSources(devices,
                                                                   count);
}

std::optional<std::wstring> CameraPlugin::GetKnownFolderPath(
    REFKNOWNFOLDERID folder_id) {
  ComHeapPtr<wchar_t> known_folder_path;
  // KF_FLAG_CREATE opens the folder with write intent even if it already
  // exists, so this acts also as write permission check.
  HRESULT hr = SHGetKnownFolderPath(folder_id, KF_FLAG_CREATE, nullptr,
                                    &known_folder_path);
  if (FAILED(hr)) {
    return std::nullopt;
  }

  return std::wstring(known_folder_path);
}

std::optional<std::string> CameraPlugin::GetCaptureDirectory(
    REFKNOWNFOLDERID folder_id) {
  std::optional<std::wstring> known_folder_path = GetKnownFolderPath(folder_id);
  if (known_folder_path) {
    return Utf8FromUtf16(*known_folder_path) + "\\";
  }

  wchar_t temp_path[MAX_PATH + 1];
  // The returned length includes the trailing backslash.
  DWORD length = GetTempPathW(MAX_PATH + 1, temp_path);
  if (length == 0 || length > MAX_PATH) {
    return std::nullopt;
  }

  return Utf8FromUtf16(std::wstring(temp_path, length));
}

void CameraPlugin::Create(const std::string& camera_name,
                          const PlatformMediaSettings& settings,
                          std::function<void(ErrorOr<int64_t> reply)> result) {
  auto device_info = std::make_unique<CaptureDeviceInfo>();
  if (!device_info->ParseDeviceInfoFromCameraName(camera_name)) {
    return result(FlutterError("camera_error",
                               "Cannot parse device info from " + camera_name));
  }

  auto device_id = device_info->GetDeviceId();
  if (GetCameraByDeviceId(device_id)) {
    return result(
        FlutterError("camera_error",
                     "Camera with given device id already exists. Existing "
                     "camera must be disposed before creating it again."));
  }

  std::unique_ptr<camera_windows::Camera> camera =
      camera_factory_->CreateCamera(device_id);

  if (camera->HasPendingResultByType(PendingResultType::kCreateCamera)) {
    return result(
        FlutterError("camera_error", "Pending camera creation request exists"));
  }

  if (camera->AddPendingIntResult(PendingResultType::kCreateCamera,
                                  std::move(result))) {
    bool initialized =
        camera->InitCamera(texture_registrar_, messenger_, settings);
    if (initialized) {
      cameras_.push_back(std::move(camera));
    }
  }
}

void CameraPlugin::Initialize(
    int64_t camera_id,
    std::function<void(ErrorOr<PlatformSize> reply)> result) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return result(FlutterError("camera_error", "Camera not created"));
  }

  if (camera->HasPendingResultByType(PendingResultType::kInitialize)) {
    return result(
        FlutterError("camera_error", "Pending initialization request exists"));
  }

  if (camera->AddPendingSizeResult(PendingResultType::kInitialize,
                                   std::move(result))) {
    auto cc = camera->GetCaptureController();
    assert(cc);
    cc->StartPreview();
  }
}

ErrorOr<flutter::EncodableList> CameraPlugin::GetSupportedPreviewSizes(
    int64_t camera_id) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return FlutterError("camera_error", "Camera not created");
  }
  auto cc = camera->GetCaptureController();
  if (!cc) {
    return FlutterError("camera_error", "Camera not created");
  }

  flutter::EncodableList sizes;
  for (const auto& size : cc->GetSupportedPreviewSizes()) {
    sizes.push_back(flutter::CustomEncodableValue(
        PlatformSize(size.first, size.second)));
  }
  return sizes;
}

ErrorOr<flutter::EncodableList> CameraPlugin::GetSupportedVideoFormats(
    int64_t camera_id) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return FlutterError("camera_error", "Camera not created");
  }
  auto cc = camera->GetCaptureController();
  if (!cc) {
    return FlutterError("camera_error", "Camera not created");
  }

  flutter::EncodableList formats;
  for (const auto& format : cc->GetSupportedVideoFormats()) {
    formats.push_back(flutter::CustomEncodableValue(format));
  }
  return formats;
}

std::optional<FlutterError> CameraPlugin::SetVideoFormat(
    int64_t camera_id, int64_t width, int64_t height, int64_t frame_rate) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return FlutterError("camera_error", "Camera not created");
  }
  auto cc = camera->GetCaptureController();
  if (!cc) {
    return FlutterError("camera_error", "Camera not created");
  }
  cc->SetPreferredFormat(static_cast<uint32_t>(width),
                         static_cast<uint32_t>(height),
                         static_cast<uint32_t>(frame_rate));
  return std::nullopt;
}

void CameraPlugin::PausePreview(
    int64_t camera_id,
    std::function<void(std::optional<FlutterError> reply)> result) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return result(FlutterError("camera_error", "Camera not created"));
  }

  if (camera->HasPendingResultByType(PendingResultType::kPausePreview)) {
    return result(
        FlutterError("camera_error", "Pending pause preview request exists"));
  }

  if (camera->AddPendingVoidResult(PendingResultType::kPausePreview,
                                   std::move(result))) {
    auto cc = camera->GetCaptureController();
    assert(cc);
    cc->PausePreview();
  }
}

void CameraPlugin::ResumePreview(
    int64_t camera_id,
    std::function<void(std::optional<FlutterError> reply)> result) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return result(FlutterError("camera_error", "Camera not created"));
  }

  if (camera->HasPendingResultByType(PendingResultType::kResumePreview)) {
    return result(
        FlutterError("camera_error", "Pending resume preview request exists"));
  }

  if (camera->AddPendingVoidResult(PendingResultType::kResumePreview,
                                   std::move(result))) {
    auto cc = camera->GetCaptureController();
    assert(cc);
    cc->ResumePreview();
  }
}

void CameraPlugin::StartVideoRecording(
    int64_t camera_id,
    std::function<void(std::optional<FlutterError> reply)> result) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return result(FlutterError("camera_error", "Camera not created"));
  }

  if (camera->HasPendingResultByType(PendingResultType::kStartRecord)) {
    return result(
        FlutterError("camera_error", "Pending start recording request exists"));
  }

  std::optional<std::string> path;
  if (std::optional<std::string> directory =
          GetCaptureDirectory(FOLDERID_Videos)) {
    path = GetFilePathForVideo(*directory);
  }

  if (path) {
    if (camera->AddPendingVoidResult(PendingResultType::kStartRecord,
                                     std::move(result))) {
      auto cc = camera->GetCaptureController();
      assert(cc);
      cc->StartRecord(*path);
    }
  } else {
    return result(
        FlutterError("system_error", "Failed to get path for video capture"));
  }
}

void CameraPlugin::StopVideoRecording(
    int64_t camera_id, std::function<void(ErrorOr<std::string> reply)> result) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return result(FlutterError("camera_error", "Camera not created"));
  }

  if (camera->HasPendingResultByType(PendingResultType::kStopRecord)) {
    return result(
        FlutterError("camera_error", "Pending stop recording request exists"));
  }

  if (camera->AddPendingStringResult(PendingResultType::kStopRecord,
                                     std::move(result))) {
    auto cc = camera->GetCaptureController();
    assert(cc);
    cc->StopRecord();
  }
}

void CameraPlugin::TakePicture(
    int64_t camera_id, std::function<void(ErrorOr<std::string> reply)> result) {
  auto camera = GetCameraByCameraId(camera_id);
  if (!camera) {
    return result(FlutterError("camera_error", "Camera not created"));
  }

  if (camera->HasPendingResultByType(PendingResultType::kTakePicture)) {
    return result(
        FlutterError("camera_error", "Pending take picture request exists"));
  }

  std::optional<std::string> directory = GetCaptureDirectory(FOLDERID_Pictures);
  if (directory) {
    if (camera->AddPendingStringResult(PendingResultType::kTakePicture,
                                       std::move(result))) {
      auto cc = camera->GetCaptureController();
      assert(cc);
      cc->TakePicture(GetFilePathForPicture(*directory));
    }
  } else {
    return result(
        FlutterError("system_error", "Failed to get capture path for picture"));
  }
}

std::optional<FlutterError> CameraPlugin::Dispose(int64_t camera_id) {
  DisposeCameraByCameraId(camera_id);
  return std::nullopt;
}

}  // namespace camera_windows
