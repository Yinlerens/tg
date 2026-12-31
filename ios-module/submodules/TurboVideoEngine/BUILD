load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Optional KSPlayer fallback:
# To enable KSPlayer for exotic offline formats (MKV / VP9 / software AV1 on older devices),
# place KSPlayer.xcframework (plus FFmpegKit/Libavcodec xcframeworks) under //third-party/KSPlayer,
# add "//third-party/KSPlayer:KSPlayer" to deps below, and add "-DTURBO_ENABLE_KSPLAYER" to copts.

swift_library(
    name = "TurboVideoEngine",
    module_name = "TurboVideoEngine",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/AsyncDisplayKit:AsyncDisplayKit",
        "//submodules/Display:Display",
        "//submodules/Postbox:Postbox",
        "//submodules/TelegramCore:TelegramCore",
        "//submodules/SSignalKit/SwiftSignalKit:SwiftSignalKit",
        "//submodules/MediaPlayer:UniversalMediaPlayer",
        "//submodules/AccountContext:AccountContext",
        "//submodules/TelegramPresentationData:TelegramPresentationData",
        "//submodules/PhotoResources:PhotoResources",
        "//submodules/TelegramAudio:TelegramAudio",
        "//submodules/Utils/RangeSet:RangeSet",
        "//submodules/UIKitRuntimeUtils:UIKitRuntimeUtils",
        "//submodules/ItemListUI:ItemListUI",
        "//submodules/PresentationDataUtils:PresentationDataUtils",
    ],
    visibility = [
        "//visibility:public",
    ],
)
