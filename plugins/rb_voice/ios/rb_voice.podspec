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
  s.dependency 'onnxruntime-c', '1.30.0'
  s.frameworks       = 'AVFoundation', 'AudioToolbox', 'CoreAudio', 'Accelerate'
  s.requires_arc     = true
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
