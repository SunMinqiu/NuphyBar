import Foundation
import Testing
@testable import AgentLightCore

@Test("Claude native version binaries are recognized only inside its managed installation")
func claudeNativeVersionOwnerPaths() {
    let home = URL(fileURLWithPath: "/test/home")
    let managed = home.appending(path: ".local/share/claude/versions/2.1.333")
    #expect(AgentProcessOwner.matchesExecutable(managed, provider: .claudeCode, home: home))
    #expect(!AgentProcessOwner.matchesExecutable(managed, provider: .codex, home: home))
    #expect(!AgentProcessOwner.matchesExecutable(URL(fileURLWithPath: "/tmp/2.1.333"), provider: .claudeCode, home: home))
    #expect(!AgentProcessOwner.matchesExecutable(home.appending(path: ".local/share/claude/versions/helper"),
        provider: .claudeCode, home: home))
    #expect(AgentProcessOwner.matchesExecutable(URL(fileURLWithPath: "/opt/bin/claude"), provider: .claudeCode, home: home))
    #expect(AgentProcessOwner.matchesExecutable(URL(fileURLWithPath: "/opt/bin/claude-code"), provider: .claudeCode, home: home))
    #expect(AgentProcessOwner.matchesExecutable(URL(fileURLWithPath: "/opt/bin/codex"), provider: .codex, home: home))
}
