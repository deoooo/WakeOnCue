// swift-tools-version: 5.9
import PackageDescription

// Official iOS XCFramework, with ONNX Runtime linked into the framework. Both the device
// and simulator slices use the same C API as WakeOnCue on Mac.
let package = Package(
  name: "SpeakerRuntime",
  platforms: [.iOS("18.0")],
  products: [.library(name: "SpeakerRuntime", targets: ["SherpaOnnxC"])],
  targets: [
    .binaryTarget(
      name: "SherpaOnnxC",
      url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.1-ios-shared-onnxruntime-static.xcframework.zip",
      checksum: "fc4c665e694322ced5393aafafaae6bb3e0a7449d98d5db60bc220ac7ac4cbc9")
  ]
)
