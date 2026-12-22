// U-29 mutation-kill tests covering surviving mutants M03, M04, M05, M06, and M18.

import Foundation
import Testing

@testable import SentinelCore

@Suite("Router Mutation Kills")
struct RouterMutationTests {
    // M03: DeepLinkParser rejects userinfo even without a password.
    @Test("Rejects sentinel:// deep link with userinfo without password (M03)")
    func rejectsUserinfoWithoutPassword() {
        #expect(DeepLinkParser.parse(string: "sentinel://user@live/cam1") == nil)
    }

    // M04: DeepLinkParser rejects query components.
    @Test("Rejects sentinel:// deep link with query string (M04)")
    func rejectsQueryString() {
        #expect(DeepLinkParser.parse(string: "sentinel://live/cam1?foo=bar") == nil)
    }

    // M05: DeepLinkParser rejects fragment components.
    @Test("Rejects sentinel:// deep link with fragment (M05)")
    func rejectsFragment() {
        #expect(DeepLinkParser.parse(string: "sentinel://live/cam1#frag") == nil)
    }

    // M06: DeepLinkParser rejects extra path segments beyond the route's arity.
    @Test("Rejects sentinel://live deep link with extra path segment (M06)")
    func rejectsExtraPathSegment() {
        #expect(DeepLinkParser.parse(string: "sentinel://live/cam1/extra") == nil)
    }

    // M18: AccountMenuContent.roleLabel matches session kind and role.
    @Test("AccountMenuContent.roleLabel is nil for authOff/bypass and matches role for person/device (M18)")
    func accountMenuRoleLabels() {
        let authOff = AccountMenuContent.build(
            for: AppPrincipal(role: .admin, sessionKind: .authOff)
        )
        #expect(authOff.roleLabel == nil)

        let bypass = AccountMenuContent.build(
            for: AppPrincipal(role: .viewer, sessionKind: .bypass)
        )
        #expect(bypass.roleLabel == nil)

        let personAdmin = AccountMenuContent.build(
            for: AppPrincipal(role: .admin, sessionKind: .person, displayName: "Admin User")
        )
        #expect(personAdmin.roleLabel == "Admin")

        let personOperator = AccountMenuContent.build(
            for: AppPrincipal(role: .operatorRole, sessionKind: .person, displayName: "Bob")
        )
        #expect(personOperator.roleLabel == "Operator")

        let personViewer = AccountMenuContent.build(
            for: AppPrincipal(role: .viewer, sessionKind: .person, displayName: "Alice")
        )
        #expect(personViewer.roleLabel == "Viewer")

        let deviceAdmin = AccountMenuContent.build(
            for: AppPrincipal(role: .admin, sessionKind: .device, displayName: "Control Room")
        )
        #expect(deviceAdmin.roleLabel == "Admin")

        let deviceOperator = AccountMenuContent.build(
            for: AppPrincipal(role: .operatorRole, sessionKind: .device, displayName: "Guard Desk")
        )
        #expect(deviceOperator.roleLabel == "Operator")

        let deviceViewer = AccountMenuContent.build(
            for: AppPrincipal(role: .viewer, sessionKind: .device, displayName: "Lobby TV")
        )
        #expect(deviceViewer.roleLabel == "Viewer")
    }
}
