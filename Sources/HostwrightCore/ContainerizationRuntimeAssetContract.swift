import Foundation

public enum ContainerizationRuntimeAssetContract {
    public static let frameworkVersion = "0.35.0"
    public static let frameworkRevision = "44bec8b9933bc491d0cbf44abac90a1f6aaebf6b"

    public static let initImageManifestDigest =
        "f64df27e6091269672d4ff291cd6d3d00dd03126be314b54a7a14512e102ff7e"
    public static let initImageManifestSize: Int64 = 406
    public static let initImageImportedIndexSHA256 =
        "904af99c040f3faab20f029d4f72cbb6216c362ab859fe2b520dff53df21d5a0"
    public static let initImageImportedIndexSize: Int64 = 358
    public static let initImageConfigurationDigest =
        "50da7faa434de6c2a0c8db78b4c106670b799c1ca517817e10c8b7db357822bd"
    public static let initImageConfigurationSize: Int64 = 151
    public static let initImageLayerDigest =
        "a29cc64485925deebd0148db20c73b75f442f41f81b5912af9418a69622faf9b"
    public static let initImageLayerSize: Int64 = 67_299_783
    public static let initImageIndexJSONSHA256 =
        "b5fcdc8cb6f322ad0546890aef94747744a5e741f717ac1db967690037f4ea8e"
    public static let initImageIndexJSONSize: Int64 = 240
    public static let initImageLayoutSHA256 =
        "18f0797eab35a4597c1e9624aa4f15fd91f6254e5538c1e0d193b2a95dd4acc6"
    public static let initImageLayoutSize: Int64 = 30
    public static var initImageReference: String {
        "untagged@sha256:\(initImageManifestDigest)"
    }

    public static let kernelFileName = "vmlinux-6.18.55-186"
    public static let kernelSHA256 =
        "f9f44ee7f47457dce364e494633d1056950f22301aeba1c8f01f665d958f3adf"
    public static let kernelSize: Int64 = 16_151_040

    public static let guestNetworkPolicyLoaderSHA256 =
        "eec0f5c4528f87cf89724474c48dc69fa1bec1511f42e06b3ad9e400b19a2fda"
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
