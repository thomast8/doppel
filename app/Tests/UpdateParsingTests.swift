import XCTest
@testable import DoppelMenuBar

// XCTest rather than swift-testing: the Command Line Tools carry Testing's
// swiftmodule but not a loadable Testing.framework, so swift-testing compiles
// there and then fails at launch. Both frameworks need Xcode's toolchain in
// practice, so this uses the mature one. `app/test.zsh` finds a toolchain that
// has it, whatever `xcode-select` happens to point at.
final class UpdateParsingTests: XCTestCase {
    func testClaudeProfilesAndPermissionsKeepTheirNamespace() {
        let row = "personal\tPersonal\t/Applications/Personal.app\tinstalled\tF28C28\tclone\n"
        let chatgpt = InstanceStore.parsePorcelain(row).first!
        let claude = InstanceStore.parsePorcelain(row, appKind: .claude).first!
        XCTAssertEqual(chatgpt.id, "personal")
        XCTAssertEqual(claude.id, "claude/personal")
        XCTAssertEqual(claude.appKind.cliPrefix + ["launch", claude.name],
                       ["--app", "claude", "launch", "Personal"])
        let permission = PermissionIssue.parseStatuses("personal\tPersonal\tmicrophone\tdenied\n", appKind: .claude).first!
        XCTAssertEqual(permission.instanceID, claude.id)
        XCTAssertEqual(permission.appKind, .claude)
        XCTAssertFalse(claude.usesBuiltInBrowser)
    }

    @MainActor
    func testOfficialClaudeActivityUsesItsOwnProfileStatus() {
        let store = InstanceStore(testingWithoutStartup: true)
        let row = "personal\tPersonal\t/Applications/Personal.app\tinstalled\t\tvendor"
        let claude = InstanceStore.parsePorcelain(row, appKind: .claude)[0]
        for state in ["running", "untracked", "stopped"] {
            store.runningClaudeEngineIDs = InstanceStore.runningClaudeIDs("assigned\tpersonal\tPersonal\t" + state)
            XCTAssertEqual(store.isRunning(claude), state != "stopped")
            XCTAssertFalse(store.isRunning(InstanceStore.parsePorcelain(row)[0]))
        }
        let rows = """
        assigned\tpersonal\tPersonal\trunning
        assigned\twork\tWork\tuntracked
        assigned\tother\tOther\tstopped
        """
        XCTAssertEqual(InstanceStore.runningClaudeIDs(rows), ["claude/personal", "claude/work"])
        XCTAssertTrue(InstanceStore.runningClaudeIDs("unassigned").isEmpty)
    }

    func testEngineSwitchUsesEachAppsOwnCommands() {
        XCTAssertEqual(InstanceStore.engineAssignArguments(.chatgpt, name: "Personal", quitRunning: false),
                       ["browser", "assign", "Personal"])
        XCTAssertEqual(InstanceStore.engineAssignArguments(.chatgpt, name: "Personal", quitRunning: true),
                       ["browser", "assign", "--quit-running", "Personal"])
        XCTAssertEqual(InstanceStore.engineReleaseArguments(.chatgpt, name: "Personal"),
                       ["browser", "release", "--quit-running"])
        // The Claude CLI takes no --quit-running: the menu quits the clone itself.
        XCTAssertEqual(InstanceStore.engineAssignArguments(.claude, name: "Claude Veridue", quitRunning: true),
                       ["--app", "claude", "engine", "assign", "Claude Veridue"])
        XCTAssertEqual(InstanceStore.engineReleaseArguments(.claude, name: "Claude Veridue"),
                       ["--app", "claude", "engine", "release", "Claude Veridue"])
    }

    func testClaudeEngineAssignmentClassifiesWhatBlocksIt() {
        let name = "Claude Veridue"
        XCTAssertEqual(InstanceStore.claudeEngineBlocker(
            "doppel: Quit the Claude window using this profile before assigning the official engine.", name: name),
                       .cloneRunning)
        // After a Doppel update the clone still carries the previous CLI.
        XCTAssertEqual(InstanceStore.claudeEngineBlocker(
            "doppel: 'Claude Veridue' is not ready for transparent Official engine routing. Rebuild the profile before assigning or launching the official engine.",
            name: name), .needsRebuild)
        // After a Claude update the clone was built from another Claude version.
        XCTAssertEqual(InstanceStore.claudeEngineBlocker(
            "doppel: 'Claude Veridue' was built from Claude 18.21953.0, but the official engine is 18.35363.0. Rebuild the profile first so Electron never opens it with a mismatched version.",
            name: name), .needsRebuild)
        XCTAssertEqual(InstanceStore.claudeEngineBlocker(
            "doppel: 'Claude Work' was built from Claude 18.21953.0, but the official engine is 18.35363.0. Rebuild the profile first so Electron never opens it with a mismatched version.",
            name: name), .other)
        XCTAssertEqual(InstanceStore.claudeEngineBlocker(
            "doppel: official Claude failed vendor signature validation", name: name), .other)
    }

    func testClaudeSwitchRebuildsWithoutReopeningTheCloneFirst() {
        XCTAssertEqual(InstanceStore.claudeSwitchSteps(name: "Claude Veridue", rebuild: false),
                       [CLIStep(arguments: ["--app", "claude", "engine", "assign", "Claude Veridue"])])
        XCTAssertEqual(InstanceStore.claudeSwitchSteps(name: "Claude Veridue", rebuild: true), [
            CLIStep(arguments: ["--app", "claude", "rebuild", "Claude Veridue"],
                    environment: ["DOPPEL_RELAUNCH": "0"]),
            CLIStep(arguments: ["--app", "claude", "engine", "assign", "Claude Veridue"]),
        ])
    }

    func testEngineLabelNamesTheOfficialApp() {
        let row = "personal\tPersonal\t/Applications/Personal.app\tinstalled\t\t"
        XCTAssertEqual(InstanceStore.parsePorcelain(row + "vendor", appKind: .claude)[0].engineLabel, "Official Claude")
        XCTAssertEqual(InstanceStore.parsePorcelain(row + "vendor")[0].engineLabel, "Official ChatGPT")
        XCTAssertEqual(InstanceStore.parsePorcelain(row + "clone", appKind: .claude)[0].engineLabel, "Doppel")
    }

    func testAgentHomeFieldIsOptionalAndPreservesDelimiterCharacters() {
        let row = "one\tOne\t/Applications/One.app\tinstalled\t\tclone"
        XCTAssertNil(InstanceStore.parsePorcelain(row).first?.agentHome)
        let home = "/tmp/Account\twith\nseparators"
        let encoded = Data(home.utf8).base64EncodedString()
        XCTAssertEqual(InstanceStore.parsePorcelain(row + "\t" + encoded).first?.agentHome, home)
        XCTAssertNil(InstanceStore.parsePorcelain(row + "\tnot-base64!").first?.agentHome)
    }

    func testCreatorMicroAssignmentParsing() {
        XCTAssertEqual(InstanceStore.parseCreatorMicroOwner("owner\tchatgpt-veridue\n"), "chatgpt-veridue")
        XCTAssertNil(InstanceStore.parseCreatorMicroOwner("owner\t\n"))
        XCTAssertNil(InstanceStore.parseCreatorMicroOwner("Creator Micro: no clone assigned\n"))
        XCTAssertNil(InstanceStore.parseCreatorMicroOwner("owner\tfirst\tsecond\n"))
    }

    // Kept so every assertion below reads exactly as it did when this was a
    // standalone program. The only change is that a failure now reports its own
    // call site and the run keeps going instead of exiting on the first one.
    private func expect(
        _ condition: @autoclosure () -> Bool, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    @MainActor
    func testBetaChannelSelection() {
        XCTAssertEqual(DoppelUpdater.selectedFeed(betaPreference: nil, bundledFeed: DoppelUpdater.stableFeed), DoppelUpdater.stableFeed)
        XCTAssertEqual(DoppelUpdater.selectedFeed(betaPreference: true, bundledFeed: DoppelUpdater.stableFeed), DoppelUpdater.betaFeed)
        XCTAssertEqual(DoppelUpdater.selectedFeed(betaPreference: false, bundledFeed: DoppelUpdater.betaFeed), DoppelUpdater.stableFeed)
        XCTAssertEqual(DoppelUpdater.selectedFeed(betaPreference: nil, bundledFeed: DoppelUpdater.betaFeed), DoppelUpdater.betaFeed)
        XCTAssertEqual(DoppelUpdater.selectedFeed(betaPreference: nil, bundledFeed: "http://localhost:1234/appcast.xml"), "http://localhost:1234/appcast.xml")
    }

    func testUpdateAndPermissionParsing() {
        let installPrompt = DoppelUpdatePromptModel(
            currentVersion: "1.0.9", availableVersion: "1.1.0",
            informationOnly: false, critical: false)
        expect(installPrompt.title == "Doppel 1.1.0 is ready",
               "an installable release should be presented as ready")
        expect(installPrompt.detail.contains("verified before installation"),
               "the prompt must describe the real verification boundary")
        expect(installPrompt.primaryActionTitle == "Install Update",
               "an installable release should offer installation")

        let informationPrompt = DoppelUpdatePromptModel(
            currentVersion: "1.0.9", availableVersion: "2.0",
            informationOnly: true, critical: false)
        expect(informationPrompt.primaryActionTitle == "View Update",
               "an information-only release must not offer an invalid install action")

        let output = "available\t6067\t26.727.40816\t6119\t26.727.51351\thttps://example.invalid/update.zip\t0\n"
        expect(
            VendorUpdate.parse(output) == VendorUpdate(
                state: .available,
                currentBuild: "6067",
                currentVersion: "26.727.40816",
                targetBuild: "6119",
                targetVersion: "26.727.51351",
                staleInstanceCount: 0),
            "available update should parse")

        let ready = "ready\t6067\t26.727.40816\t6119\t26.727.51351\thttps://example.invalid/update.zip\t0\n"
        expect(VendorUpdate.parse(ready)?.state == .ready, "prepared update should parse as ready")
        expect(VendorUpdate.parse(
            "current\t6119\t26.727.51351\t6119\t26.727.51351\thttps://example.invalid/update.zip\t0\n") == nil,
            "current build should not prompt")
        expect(VendorUpdate.parse("available\tbroken") == nil, "malformed output should not prompt")
        expect(VendorUpdate.parse(
            "available\t6119\tnewer\t6067\tolder\thttps://example.invalid/update.zip\t0\n") == nil,
            "backwards update should not prompt")
        // A six-column line from an older CLI still has to parse, so an app
        // updated ahead of its CLI keeps offering vendor updates.
        expect(VendorUpdate.parse(
            "available\t6067\t26.727.40816\t6119\t26.727.51351\thttps://example.invalid/update.zip\n")?
            .targetBuild == "6119",
            "output without the stale column should still offer the update")

        // ChatGPT's own updater moves the primary alone. The feed then agrees
        // with the installed build while the instances are behind, and the
        // build to apply is the installed one — there is nothing to download.
        let drift = "stale-instances\t6662\t26.810.52044\t6662\t26.810.52044\thttps://example.invalid/update.zip\t2\n"
        expect(
            VendorUpdate.parse(drift) == VendorUpdate(
                state: .staleInstances,
                currentBuild: "6662",
                currentVersion: "26.810.52044",
                targetBuild: "6662",
                targetVersion: "26.810.52044",
                staleInstanceCount: 2),
            "instances left behind by the vendor updater should be offered a rebuild")
        expect(VendorUpdate.parse(
            "stale-instances\t6662\t26.810.52044\t6662\t26.810.52044\thttps://example.invalid/update.zip\t0\n") == nil,
            "a drift row counting no stale instance must not interrupt anyone")
        expect(VendorUpdate.parse(
            "stale-instances\t6662\t26.810.52044\t6662\t26.810.52044\thttps://example.invalid/update.zip\n") == nil,
            "a drift row without a count must not interrupt anyone")
        // The CLI counts instances ahead of the primary in a further column and
        // never folds them into the rebuild offer; the app has to keep reading
        // the column it knows regardless of what follows it.
        let driftWithAhead = "stale-instances\t6662\t26.810.52044\t6662\t26.810.52044\thttps://example.invalid/update.zip\t2\t1\n"
        expect(VendorUpdate.parse(driftWithAhead) == VendorUpdate.parse(drift),
               "a further column must not change how the drift row reads")
        expect(MenuContent.bannerButtonTitle(VendorUpdate.parse(drift)!) == "Rebuild",
            "the menu must offer the rebuild rather than installing a version already present")
        expect(MenuContent.bannerButtonTitle(VendorUpdate.parse(ready)!) == "Restart and Update",
            "a prepared vendor update should still offer the restart")

        // Claude builds are dotted and must compare as versions, not as text.
        let claudeDrift = "stale-instances\t4.4212.0\t4.4212.0\t4.4212.0\t4.4212.0\t\t2\t0\n"
        expect(VendorUpdate.parse(claudeDrift, app: .claude) == VendorUpdate(
                app: .claude, state: .staleInstances, currentBuild: "4.4212.0", currentVersion: "4.4212.0",
                targetBuild: "4.4212.0", targetVersion: "4.4212.0", staleInstanceCount: 2),
            "Claude instances left behind should be offered a rebuild")
        expect(VendorUpdate.parse("current\t4.4212.0\t4.4212.0\t4.4212.0\t4.4212.0\t\t0\t0\n", app: .claude) == nil,
               "a current Claude must not prompt")
        let claudeAvailable = "available\t4.4212.0\t4.4212.0\t4.5000.0\t4.5000.0\t\t2\n"
        let claudeOffer = VendorUpdate.parse(claudeAvailable, app: .claude)
        expect(claudeOffer?.targetVersion == "4.5000.0" && claudeOffer?.staleInstanceCount == 2,
               "a Claude release offer should preserve the count of older clones")
        expect(claudeOffer.map(MenuContent.bannerButtonTitle) == "Download",
               "a Claude release offer starts Doppel's download")
        let claudeReady = claudeAvailable.replacingOccurrences(of: "available", with: "ready")
        expect(VendorUpdate.parse(claudeReady, app: .claude).map(MenuContent.bannerButtonTitle) == "Restart and Update",
               "a staged Claude build offers installation through Doppel")
        expect(VendorUpdate.parse("stale-instances\t4.x.0\t4.x.0\t4.x.0\t4.x.0\t\t2\n", app: .claude) == nil,
               "a build that is not a version must not prompt")
        expect(VendorUpdate.isBuild("4.10.0", newerThan: "4.9.0"),
               "dotted builds compare numerically per component")
        expect(!VendorUpdate.isBuild("6067", newerThan: "6119"), "integer builds still compare as numbers")
        expect(InstalledVendor.parse(claudeDrift, app: .claude)?.display == "4.4212.0",
               "a Claude version that is also its build should not be shown twice")

        // The apply result decides which completion alert is honest, so its
        // outcome word has to survive a progress line printed ahead of it.
        expect(InstanceStore.resultFields("Downloading…\nreconciled\t6662\t6662\t2\t1\n").first == "reconciled",
               "the outcome word should be read from the last line")
        expect(InstanceStore.resultFields("updated\t6644\t6662\t2\t1\n")[4] == "1",
               "the reopened count should survive the split")
        expect(InstanceStore.resultFields("   ").isEmpty, "blank output should yield no fields")

        // The installed build is shown in the menu even when nothing is being
        // offered, so it has to survive the case that produces no prompt.
        expect(InstalledVendor.parse(
            "current\t6119\t26.727.51351\t6119\t26.727.51351\thttps://example.invalid/update.zip\t0\n")
            == InstalledVendor(build: "6119", version: "26.727.51351"),
            "an up-to-date check should still yield the installed build")
        expect(InstalledVendor.parse(drift) == InstalledVendor(build: "6662", version: "26.810.52044"),
               "a drift row should still report the installed build for the menu")
        expect(InstalledVendor.parse(output) == InstalledVendor(build: "6067", version: "26.727.40816"),
               "an available update should report the build still installed, not the target")
        expect(InstalledVendor.parse(ready)?.build == "6067",
               "a prepared update should also report the installed build")
        expect(InstalledVendor.parse(output)?.display == "26.727.40816 (6067)",
               "the menu label should read version then build")
        expect(InstalledVendor.parse("available\tbroken") == nil,
               "a malformed line should yield no version rather than a wrong one")
        expect(InstalledVendor.parse("rollbacks\t3\tsomething") == nil,
               "a row from another command must not be read as a version")
        expect(InstalledVendor.parse("current\t6119\t\n") == nil,
               "an empty version field should be rejected")

        // A source build can be missing either version key, and the menu row
        // must still read like a version rather than "Doppel  ()".
        expect(MenuContent.versionLabel(short: "1.0.0", build: "10") == "Doppel 1.0.0 (10)",
               "both keys present should read version then build")
        expect(MenuContent.versionLabel(short: "1.0.0", build: nil) == "Doppel 1.0.0",
               "a missing build should not leave empty parentheses")
        expect(MenuContent.versionLabel(short: nil, build: "10") == "Doppel build 10",
               "a build alone should say so rather than posing as a version")
        expect(MenuContent.versionLabel(short: nil, build: nil) == "Doppel (version unknown)",
               "no version information should be stated plainly")
        expect(MenuContent.versionLabel(short: "  ", build: "") == "Doppel (version unknown)",
               "blank keys should be treated as absent, not printed")

        let permissionOutput = """
            personal\tChatGPT Personal\tmicrophone\tdenied
            personal\tChatGPT Personal\tcamera\tgranted
            veridue\tChatGPT Veridue\tpermission-check\toutdated
            test\tChatGPT Test\tscreen-recording\tunconfirmed
            test\tChatGPT Test\tcamera\tnot-requested
            """
        let statuses = PermissionIssue.parseStatuses(permissionOutput)
        let permissions = PermissionIssue.parse(permissionOutput)
        expect(statuses.count == 5, "every permission row should remain visible in the status submenu")
        expect(permissions.count == 2, "only explicit denials and checker failures should become issues")
        expect(permissions[0].label == "Microphone", "permission keys should have user-facing labels")
        expect(statuses[1].statusLabel == "Granted", "granted permissions should be labelled honestly")
        expect(!statuses[3].needsAttention, "an unconfirmable boolean must not be reported as missing")
        expect(!statuses[4].needsAttention, "an unused optional capability must not raise a warning")
        expect(statuses[0].action == .openSettings,
               "a denied permission must open Settings instead of trying a request that cannot reprompt")
        expect(statuses[1].action == .openSettings,
               "a granted permission row should remain a useful Settings shortcut")
        expect(statuses[2].action == .unavailable,
               "an outdated checker cannot perform a permission action")
        expect(statuses[3].action == .requestNative,
               "an unconfirmed boolean permission should run its native request first")
        expect(statuses[4].action == .requestNative,
               "a not-requested capability must request natively so macOS registers the app")
        expect(!statuses[4].nativeRequestCanStayInconclusive,
               "a conclusive not-requested row must stay retryable, never parked on Settings")
        expect(statuses[3].nativeRequestCanStayInconclusive,
               "a boolean-only check should fall back to Settings after one native attempt")
        expect(statuses[0].settingsURL?.absoluteString.contains("Privacy_Microphone") == true,
               "permission rows should open their exact System Settings pane")
        let notification = PermissionIssue(
            instanceID: "personal", instanceName: "ChatGPT Personal",
            permission: "notifications", status: "granted")
        expect(notification.settingsURL?.absoluteString.contains("Notifications-Settings") == true,
               "a granted Notifications row must remain actionable rather than greyed out")
        let exactPanes = [
            "accessibility": "Privacy_Accessibility",
            "screen-recording": "Privacy_ScreenCapture",
            "microphone": "Privacy_Microphone",
            "camera": "Privacy_Camera",
            "notifications": "Notifications-Settings",
        ]
        for (key, pane) in exactPanes {
            let row = PermissionIssue(
                instanceID: "test", instanceName: "ChatGPT Test",
                permission: key, status: "denied")
            expect(row.settingsURL?.absoluteString.contains(pane) == true,
                   "\(key) should open its exact Settings pane")
        }
        let unknown = PermissionIssue(
            instanceID: "test", instanceName: "ChatGPT Test",
            permission: "unknown-capability", status: "not-requested")
        expect(unknown.action == .unavailable && unknown.settingsURL == nil,
               "unknown capabilities must never be forwarded to the launcher")

        let nativeTools = NativeToolsStatus.parse("""
            computer-use\tready
            chronicle\trunning\tChatGPT Veridue\t/Users/me/Applications/ChatGPT Veridue.app\t12
            rollbacks\t3
            in-app-browser\tunavailable-in-instances
            browser-host\tChrome\tChatGPT Personal\t/Users/me/.codex-secondary\t/Users/me/Chrome.json
            browser-host\tEdge\tChatGPT Personal\t/Users/me/.codex-secondary\t/Users/me/Edge.json
            instance\tpersonal\tChatGPT Personal\t/Users/me/Applications/ChatGPT Personal.app\tcom.openai.codex.secondary\tyes
            instance\tfresh\tChatGPT Fresh\t/Users/me/Applications/ChatGPT Fresh.app\tcom.openai.codex.fresh\tno
            """)
        expect(nativeTools?.computerUse == .ready, "Computer Use readiness should parse")
        expect(nativeTools?.chronicleHost == "ChatGPT Veridue", "shared Chronicle host should parse")
        expect(nativeTools?.chronicleIsFresh == true, "a recent Chronicle frame should be fresh")
        expect(nativeTools?.discoverableRollbacks == 3, "discoverable rollback count should parse")
        expect(nativeTools?.inAppBrowserUnavailable == true,
               "the in-app browser should report as unavailable in instances")
        expect(nativeTools?.browserHosts.count == 2, "every browser registration should parse")
        expect(nativeTools?.sharedBrowserOwner == "ChatGPT Personal",
               "browsers that agree on an owner should report it once")
        expect(nativeTools?.instancesWithBrowserHost == ["ChatGPT Personal"],
               "only an instance with its own extension host can be offered the registration")
        expect(nativeTools?.browserOwnerNames == ["ChatGPT Personal"],
               "the owner column should resolve to an instance name")

        let assignedIAB = NativeToolsStatus.parse(
            "in-app-browser\tassigned\tpersonal\tChatGPT Personal\trunning\tvalid\n")
        expect(assignedIAB?.inAppBrowserInstanceID == "personal",
               "the built-in-browser engine slot should retain the stable profile id")
        expect(assignedIAB?.inAppBrowserInstanceName == "ChatGPT Personal",
               "the assigned profile should be shown by name")
        expect(assignedIAB?.inAppBrowserRunning == true,
               "a running official engine should remain distinguishable from an assignment")
        expect(assignedIAB?.inAppBrowserVendorValid == true,
               "the menu should surface whether the official engine passed verification")
        expect(assignedIAB?.inAppBrowserUnavailable == false,
               "an assigned vendor engine must not inherit the clone-only unavailable label")

        let mismatchedIAB = NativeToolsStatus.parse(
            "in-app-browser\tassigned\ttest\tChatGPT Test\tconflict\tvalid\tmanaged\tveridue\tChatGPT Veridue\n")
        expect(mismatchedIAB?.inAppBrowserAssignmentConflicted == true,
               "a stored owner and different live official profile must be shown as a mismatch")
        expect(mismatchedIAB?.inAppBrowserRuntimeInstanceName == "ChatGPT Veridue",
               "the live official profile name should survive parsing")
        expect(mismatchedIAB?.inAppBrowserRunning == false,
               "a different live profile must not make the stored owner look running")

        let unassignedIAB = NativeToolsStatus.parse("in-app-browser\tunassigned\n")
        expect(unassignedIAB != nil && unassignedIAB?.inAppBrowserInstanceName.isEmpty == true,
               "an unassigned engine slot should still be recognized status")
        let outsideIAB = NativeToolsStatus.parse(
            "in-app-browser\tunassigned\tmanaged\tveridue\tChatGPT Veridue\n")
        expect(outsideIAB?.inAppBrowserRunningOutsideDoppel == true,
               "a managed official profile launched outside Doppel should remain visible")
        expect(outsideIAB?.inAppBrowserRuntimeInstanceID == "veridue",
               "the outside runtime should retain its stable profile id")
        // The stock app has no profile, so the slug column is empty. The menu
        // showed the process id here while the CLI was collapsing that field.
        let unmanagedIAB = NativeToolsStatus.parse(
            "in-app-browser\tunassigned\tunmanaged\t\tChatGPT\n")
        expect(unmanagedIAB?.inAppBrowserRuntimeInstanceName == "ChatGPT",
               "an unmanaged runtime should be named, not numbered")
        expect(unmanagedIAB?.inAppBrowserRuntimeInstanceID.isEmpty == true,
               "an unmanaged runtime has no profile id to report")
        expect(unmanagedIAB?.inAppBrowserRunningOutsideDoppel == true,
               "the stock app running on its own should still be visible")
        // An assigned profile alongside the stock app: the empty slug now sits
        // inside a nine-field row, so the name after it must not slide forward.
        let stockAgainstAssigned = NativeToolsStatus.parse(
            "in-app-browser\tassigned\tpersonal\tChatGPT Personal\tstopped\tvalid\tunmanaged\t\tChatGPT\n")
        expect(stockAgainstAssigned?.inAppBrowserRuntimeInstanceName == "ChatGPT",
               "an assigned row should still name the unmanaged runtime")
        expect(stockAgainstAssigned?.inAppBrowserAssignmentConflicted == true,
               "the stock app running against an assigned profile is a conflict")

        expect(InstanceStore.browserAssignmentNeedsQuit(
            "doppel: the Browser assignment needs running ChatGPT apps to quit: 'ChatGPT Test' is running."),
               "the menu should recognise the CLI's recoverable assignment conflict")
        expect(!InstanceStore.browserAssignmentNeedsQuit(
            "doppel: the official ChatGPT engine failed signature verification"),
               "non-conflict failures must retain the ordinary error alert")

        let instances = InstanceStore.parsePorcelain("""
            personal\tChatGPT Personal\t/Users/me/ChatGPT Personal.app\tinstalled\tA855F7\tvendor
            work\tChatGPT Work\t/Users/me/ChatGPT Work.app\tmissing\t1FA97E\tclone
            legacy\tChatGPT Legacy\t/Users/me/ChatGPT Legacy.app\tinstalled\t
            """)
        expect(instances.count == 3, "new and old list rows should parse together")
        expect(instances[0].usesBuiltInBrowser,
               "a vendor list row should become the built-in-browser engine")
        expect(!instances[1].usesBuiltInBrowser && !instances[2].usesBuiltInBrowser,
               "clone and legacy rows should keep the locally signed engine")

        // Two instances sharing one CODEX_HOME are both named in the column, and
        // neither should then be offered the registration it already holds.
        let shared = NativeToolsStatus.parse(
            "browser-host\tChrome\tChatGPT Veridue, ChatGPT Spare\t/Users/me/.codex\t/Users/me/Chrome.json")
        expect(shared?.browserOwnerNames == ["ChatGPT Veridue", "ChatGPT Spare"],
               "every instance sharing the owning runtime should be recognised")

        // A registration rewritten for one browser but not another is a real
        // state the menu has to distinguish from agreement.
        let split = NativeToolsStatus.parse("""
            computer-use\tidle
            browser-host\tChrome\tChatGPT Personal\t/Users/me/.codex-secondary\t/Users/me/Chrome.json
            browser-host\tEdge\tChatGPT Veridue\t/Users/me/.codex\t/Users/me/Edge.json
            """)
        expect(split?.sharedBrowserOwner == nil, "browsers that disagree should not report one owner")
        expect(split?.browserHosts.count == 2, "both sides of a split should be kept")
        expect(split?.inAppBrowserUnavailable == false,
               "an absent in-app-browser row should not claim unavailability")

        // A row a newer CLI adds must not make the whole status unreadable.
        let future = NativeToolsStatus.parse("computer-use\tready\nsome-new-row\twhatever\n")
        expect(future?.computerUse == .ready, "an unknown row should be skipped, not fatal")
        expect(NativeToolsStatus.parse("nothing-recognizable\there") == nil,
               "output with no known rows should not parse")
    }
}
