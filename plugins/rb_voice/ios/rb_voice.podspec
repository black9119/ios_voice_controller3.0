Pod::Spec.new do |s|
  s.name             = 'rb_voice'
  s.version          = '1.0.0'
  s.summary          = 'On-device RVC voice changer for Zego custom audio capture'
  s.description      = 'AVAudioEngine 采集 → 端侧 RVC（ONNX Runtime）→ PCM 回吐给 Dart'
  s.homepage         = 'https://github.com/black9119/ios_voice_controller'
  s.license          = { :type => 'MIT' }
  s.author           = { 'black9119' => 'dev@local' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.{h,m,c}'
  s.public_header_files = 'Classes/**/*.h'
  s.ios.deployment_target = '12.0'
  s.dependency 'Flutter'
  # v20：不再自建 AVAudioEngine，改成挂在 Zego 自己的采集回调上处理 PCM。
  # 需要 Zego 原生 SDK 的头文件（zego_express_engine 已经把它作为 vendored framework 装好）。
  s.dependency 'zego_express_engine'
  # ONNX Runtime 直接随插件内置：官方 pod 源 download.onnxruntime.ai 已失效，改为自带设备切片
  s.vendored_frameworks = 'Frameworks/onnxruntime.xcframework'
  s.frameworks       = 'AVFoundation', 'AudioToolbox', 'CoreAudio', 'Accelerate', 'CoreML', 'CoreFoundation', 'CoreGraphics', 'Network'
  s.libraries        = 'c++'
  s.requires_arc     = true
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end