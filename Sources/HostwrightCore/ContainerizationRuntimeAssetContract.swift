import Foundation

public enum ContainerizationRuntimeAssetContract {
    public static let frameworkVersion = "0.35.0"
    public static let frameworkRevision = "44bec8b9933bc491d0cbf44abac90a1f6aaebf6b"

    public static let initImageManifestDigest =
        "b2147d46589cb9bf6c7ad3c7ee37bf0ffe45c1cdadad4a8e5377c757cbc66471"
    public static let initImageManifestSize: Int64 = 406
    public static let initImageImportedIndexSHA256 =
        "c0a67c4add8de6e5d733314b9d8dccd38bf733f1b0a882cb4e582b0af227cb6a"
    public static let initImageImportedIndexSize: Int64 = 358
    public static let initImageConfigurationDigest =
        "708df95d6a0591f38dc4c7b76d6071c55399d8594bb8cdcab6d6d6966b64f984"
    public static let initImageConfigurationSize: Int64 = 151
    public static let initImageLayerDigest =
        "c4decc4afe7648cfbed653adc81316457b893f2a1a50bb773ac25b1463e9f62e"
    public static let initImageLayerSize: Int64 = 67_299_785
    public static let initImageIndexJSONSHA256 =
        "d28370ff24e5ef12d678e4b4d8c12fdbe5715d92d8b95c4237f81f95b2d6c169"
    public static let initImageIndexJSONSize: Int64 = 240
    public static let initImageLayoutSHA256 =
        "18f0797eab35a4597c1e9624aa4f15fd91f6254e5538c1e0d193b2a95dd4acc6"
    public static let initImageLayoutSize: Int64 = 30
    public static var initImageReference: String {
        "untagged@sha256:\(initImageManifestDigest)"
    }

    public static let kernelFileName = "vmlinux-6.18.55-186"
    public static let kernelSHA256 =
        "1810f32952517be310847f23fd66802f68d8604d0045cb0a690591c1de680493"
    public static let kernelSize: Int64 = 16_151_040

    public static let guestNetworkPolicyLoaderSHA256 =
        "8fc99d0b99f5b34d765196c49c57d13239ff8d6af7dee7bc243000baff77de3b"
    public static let guestNetworkPolicyLoaderSize: Int64 = 2_949_246

    public static let installationRelativeRoot = "share/hostwright/containerization"
    public static let kernelInstallationRelativePath =
        "\(installationRelativeRoot)/kernel/\(kernelFileName)"
    public static let initImageLayoutInstallationRelativePath =
        "\(installationRelativeRoot)/vminit"
    public static let guestNetworkPolicyLoaderFileName =
        "hostwright-netfilter"
    public static let guestNetworkPolicyLoaderInstallationRelativePath =
        "\(installationRelativeRoot)/guest/\(guestNetworkPolicyLoaderFileName)"

    public static var initImageDescriptorDigest: String {
        "sha256:\(initImageImportedIndexSHA256)"
    }

    public static var initImageVariantDigest: String {
        "sha256:\(initImageManifestDigest)"
    }
}
