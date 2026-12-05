import Foundation
import Testing
@testable import LaunchSequenceCore

@Suite("Release notes draft on a first release")
struct FirstReleaseNotesTests {
    @Test func stubNamesTheApp() {
        #expect(ReleaseNotesDraft.firstRelease(appName: "Prime Time") == "The first release of Prime Time.")
    }

    @Test func withoutATagDraftsAStubNotTheHistory() async throws {
        let repo = try Repo()
        try repo.commit("Fix unit test cannot be found issue")
        try repo.commit("Phase 0: remove stale root copies of the source")
        let lines = Lines()
        let c = try repo.countdown(lines: lines, dryRun: true)
        try await c.prepareReleaseNotes(since: nil, version: SemVer(1, 0, 0))

        #expect(lines.text.contains("The first release of Prime Time."))
        #expect(lines.text.contains("the App Store doesn't show release notes on a first version"))
        #expect(lines.text.contains("TestFlight's What to Test"))
        #expect(!lines.text.contains("Fix unit test cannot be found issue"))
        #expect(!lines.text.contains("Phase 0"))
        #expect(!lines.text.contains("- First"))
    }

    @Test func withATagStillDraftsFromCommitSubjects() async throws {
        let repo = try Repo()
        try repo.git(["tag", "1.0.0"])
        try repo.commit("Show the app version in Settings")
        let lines = Lines()
        let c = try repo.countdown(lines: lines, dryRun: true)
        try await c.prepareReleaseNotes(since: "1.0.0", version: SemVer(1, 1, 0))

        #expect(lines.text.contains("- Show the app version in Settings"))
        #expect(!lines.text.contains("- First"))
        #expect(!lines.text.contains("The first release of"))
        #expect(!lines.text.contains("TestFlight's What to Test"))
    }
}
