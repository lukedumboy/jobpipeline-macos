import Foundation

@main
struct MirroringImageStitchingFixtureTest {
    static func main() throws {
        try MirroringImageStitchingService.runSyntheticRegistrationFixtureTests()
        print("Mirroring image stitching fixture tests passed")
    }
}
