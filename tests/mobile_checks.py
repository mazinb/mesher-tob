"""Cross-platform configuration and source invariants. Run from the repository root."""
from pathlib import Path
import plistlib
import unittest
from xml.etree import ElementTree as ET

app = Path("android/app/src/main")
android = app / "java/app/hermes/android"
ios = Path("ios/Hermes")


class MobileChecks(unittest.TestCase):
    def test_pulse_scope_and_delivery(self):
        for path in (ios / "App/Pulse.swift", android / "vm/Pulse.kt"):
            code = path.read_text()
            schedule = code.split("func pulseSchedule(" if path.suffix == ".swift" else "fun Machine.pulseSchedule(")[-1]
            self.assertIn("DeviceAuth.authenticate", schedule)
            self.assertIn("planEpoch", schedule)
            self.assertIn('"local"', schedule)
            self.assertIn('"bot-chat:" + name', code)
            self.assertIn("pulseDefault",code)
            self.assertIn("appliedDelivery",schedule)
            self.assertIn("effectiveLocal",code)
            self.assertIn("pulseDestination(p) == delivery",schedule)
            self.assertIn('result["deliver"]',schedule)
            self.assertIn("enabled_toolsets", schedule)
            self.assertIn("cron/output/", code)
            self.assertIn("## Response", code)
            self.assertIn("f.truncated" if path.suffix == ".kt" else "file.truncated",code)
            self.assertIn("api/fs/list",code)
            self.assertNotIn("installSkill",code)
            self.assertNotIn("prompt.submit",code)

    def test_pulse_lifecycle(self):
        for path in (ios / "App/Alerts.swift",android / "vm/Alerts.kt"):
            source = path.read_text()
            for hook in ("pulse.erase()", "pulse.reschedule(", "pulse.refresh("):
                self.assertIn(hook,source)
        for path in (ios / "App/Pulse.swift", android / "vm/Pulse.kt"):
            code = path.read_text()
            self.assertIn("digest(body)",code)
            self.assertIn("seen",code)
            self.assertIn("retired",code)
            self.assertIn("audible(",code)
        self.assertEqual(Path("ios/Hermes.xcodeproj/project.pbxproj").read_text().count("Pulse.swift in Sources"),2)

    def test_build19_navigation(self):
        for menu,chat,editor,home,settings in [
            (ios/"App/WorkspaceMenu.swift",ios/"Views/BotChatView.swift",ios/"App/Pulse.swift",
             ios/"Views/BotsHomeView.swift",ios/"Views/SettingsView.swift"),
            (android/"ui/WorkspaceMenu.kt",android/"ui/BotChatScreen.kt",android/"ui/PulseScreen.kt",
             android/"ui/BotsHome.kt",android/"ui/Settings.kt")]:
            for label in ("Settings","Add device","SPACES","Create a space","space.id","space.symbol","Needs attention"):
                self.assertIn(label,menu.read_text())
            for token in ('"Pulse"', "SuggestionRail","PulseShortcuts","PulseHome","Morning Pulse"):
                for f in (menu,chat,home):
                    self.assertNotIn(token,f.read_text())
            for token in ("Reading list","Latest","Change icon","Move to Library","Search this space","Save & start","local only"):
                self.assertIn(token,editor.read_text())
            for token in ("Daily briefing","07:30","pulseDefault"):
                self.assertIn(token,settings.read_text())
        self.assertEqual(Path("ios/Hermes.xcodeproj/project.pbxproj").read_text().count("WorkspaceMenu.swift in Sources"),2)

    def test_home_search_and_capabilities(self):
        for file in (ios/"Views/BotsHomeView.swift",android/"ui/BotsHome.kt"):
            src=file.read_text()
            for key in ("CapabilitiesButton","Search","pulseDefault","homeBots","cachedChats","isSignedIn","visible","openSpace" if file.suffix==".swift" else "showHub","Organize bots"):
                self.assertIn(key,src)
            self.assertNotIn("Good morning",src)
            self.assertNotIn("prompt.submit",src)

    def test_home_search_first_outside_tap(self):
        home=(ios/"Views/BotsHomeView.swift").read_text()
        root=(ios/"App/HermesApp.swift").read_text()
        self.assertIn("guard searching else { return nil }", home)
        self.assertIn("HomeSearchTarget(bounds: bounds, dismiss: { searching = false })", home)
        self.assertIn("OutsideSearchField(field: proxy[target.bounds]), eoFill: true", home)
        self.assertIn(".onTapGesture { target.dismiss() }", home)
        self.assertIn('.accessibilityLabel("Clear search")', home)
        self.assertIn(".dismissHomeSearchOnOutsideTap(enabled: hub == nil && !drawer", root)
        self.assertLess(root.index(".overlay(alignment:.leading)"),root.index(".dismissHomeSearchOnOutsideTap"))

    def test_shared_control_theme(self):
        theme=(ios/"App/Theme.swift").read_text()
        self.assertIn("accessibilityReduceTransparency",theme)
        self.assertIn(".thinMaterial",theme)
        for name in ("BotsHomeView","CapabilitiesView","Composer","GroupChatView"):
            self.assertIn(".floatingSurface(",(ios/"Views"/(name+".swift")).read_text())
        drawer=(ios/"App/WorkspaceMenu.swift").read_text()
        self.assertNotIn("Color.mint",drawer)
        self.assertIn(".isSelected",drawer)
        for name in ("VaultView","ProvidersView","SettingsView","BotEditorView","RoutinesView","ChatsView"):
            self.assertIn(".workspaceBar()",(ios/"Views"/(name+".swift")).read_text())
        for name in ("BotsHome","CapabilitiesScreen","WorkspaceMenu","Composer","GroupChatScreen","Common"):
            self.assertIn(".floatingSurface(",(android/"ui"/(name+".kt")).read_text())

    def test_compact_home_dock(self):
        home=(ios/"Views/BotsHomeView.swift").read_text()
        chats=(ios/"Views/ChatsView.swift").read_text()
        root=(ios/"App/HermesApp.swift").read_text()
        self.assertIn("HomeDock(query:$query, selected:.bots",home)
        self.assertIn("HomeDock(query:$query, selected:.chats",chats)
        self.assertNotIn(".searchable(",chats)
        for token in ('TextField(placeholder,text:$query)', 'tabButton(.bots', 'tabButton(.chats',
                      'CapabilitiesButton { searching = false; capabilities() }', '.accessibilityAddTraits'):
            self.assertIn(token,home)
        self.assertEqual(root.count("selectTab:selectHomeTab"),2)
        self.assertIn("case .bots: choose(.bots)",root)
        home=(android/"ui/BotsHome.kt").read_text()
        chats=(android/"ui/ChatsScreen.kt").read_text()
        self.assertIn('HomeDock(query,{ query=it },Nav.Tab.BOTS',home)
        self.assertIn('HomeDock(query,{ query=it },Nav.Tab.CHATS',chats)
        for token in ("SearchBar(query,onChange,placeholder", "Nav.selectTab(Nav.Tab.BOTS)",
                      "Nav.selectTab(Nav.Tab.CHATS)", 'Nav.push("capabilities")', ".selectableGroup()", "role=Role.Tab"):
            self.assertIn(token,home)
        self.assertIn(".imePadding()",chats)
        self.assertIn("Modifier.weight(1f).fillMaxWidth()",chats)
        self.assertNotIn("SearchBar(",chats)

    def test_ios_microphone_exception_boundary(self):
        voice=(ios/"ViewModels/Voice.swift").read_text()
        guard=(ios/"ViewModels/MicrophoneGuard.m").read_text()
        self.assertIn("guard session.isInputAvailable, route.usable",voice)
        self.assertLess(voice.index("guard session.isInputAvailable"),voice.index("HMStartMicrophone(freshEngine, req)"))
        self.assertLess(voice.index("HMStartMicrophone(freshEngine, req)"),voice.index("engine = freshEngine"))
        self.assertNotIn(".installTap(",voice)
        self.assertIn("inputFormatForBus:0",guard)
        self.assertIn("outputFormatForBus:0",guard)
        self.assertIn("format.sampleRate > 0 && format.channelCount > 0",guard)
        self.assertLess(guard.index("!ValidFormat(hardware)"),guard.index("installTapOnBus:0"))
        self.assertIn("format:nil",guard)
        self.assertIn("@catch (NSException *exception)",guard)
        self.assertIn("Cleanup(engine, installed)",guard)
        self.assertIn("if (installed)",guard)
        project=Path("ios/Hermes.xcodeproj/project.pbxproj").read_text()
        self.assertEqual(project.count("MicrophoneGuard.m in Sources"),2)
        self.assertEqual(project.count("SWIFT_OBJC_BRIDGING_HEADER = Hermes/ViewModels/MicrophoneGuard.h"),2)
        self.assertEqual(project.count("GCC_ENABLE_OBJC_EXCEPTIONS = YES"),2)

    def test_pulse_initial_selection_compiler_workaround(self):
        code=(ios/"App/Pulse.swift").read_text()
        self.assertIn(".task { await loadPage() }",code)
        self.assertNotIn("p.items.first(where:{ $0.sid == sid && $0.ready }) ??",code)
        selector=code.split("func initialSpaceID(forSession sessionID: String?) -> String?",1)[1].split("var spaces",1)[0]
        self.assertIn("guard let sessionID else { return nil }",selector)
        self.assertLess(selector.index("item.sid == sessionID && item.ready"),selector.index("item.sid == sessionID && !item.done"))
        load=code.split("private func loadPage() async",1)[1].split("@ViewBuilder private var editorContent",1)[0]
        self.assertLess(load.index("spaceID = initialID"),load.index("spaceID = requestedID"))
        self.assertLess(load.index("guard exists else"),load.index("await store.recover"))
        self.assertLess(load.index("await store.recover"),load.index("await store.refresh"))

    def test_voice_lifecycle(self):
        voice=(ios/"ViewModels/Voice.swift").read_text()
        for token in ("guard !isListening && !isStarting", "guard attempt == listenGeneration",
                      "routeChangeNotification", "interruptionNotification", "mediaServicesWereResetNotification",
                      "AVAudioEngineConfigurationChange", "HMStopMicrophone(previous)",
                      "setActive(false, options: .notifyOthersOnDeactivation)",
                      "guard self.utterance === utterance", "guard route == InputRoute(session)"):
            self.assertIn(token,voice)
        cancel=voice.split("func cancelListening()",1)[1].split("private func failListening",1)[0]
        for token in ("listenGeneration += 1", "conversationMode = false", "isStarting = false",
                      "onFinished = nil", "teardownAudio()"):
            self.assertIn(token,cancel)
        self.assertNotIn("done?(",cancel)
        androidVoice=(android/"vm/Voice.kt").read_text()
        for token in ("if (isListening || isStarting)", "if (attempt != listenGeneration) return",
                      "r.startListening(intent)", "catch (e: Exception)", "failListening(",
                      "releaseRecognizer(cancel = true)", "id != currentUtterance", "TextToSpeech.SUCCESS"):
            self.assertIn(token,androidVoice)
        androidCancel=androidVoice.split("fun cancelListening()",1)[1].split("private fun releaseRecognizer",1)[0]
        for token in ("++listenGeneration", "conversationMode = false", "isStarting = false",
                      "onFinished = null", "releaseRecognizer(cancel = true)"):
            self.assertIn(token,androidCancel)
        self.assertNotIn("invoke",androidCancel)

    def test_compact_bot_rows(self):
        for file,loop,avatar,badge in [
            (ios/"Views/BotsHomeView.swift","ForEach(machine.homeBots)","BotAvatar(bot: bot, size: 52)",".topTrailing"),
            (android/"ui/BotsHome.kt","for (bot in machine.homeBots)","BotAvatar(bot, 52.dp)","Alignment.TopEnd")]:
            src=file.read_text()
            for token in (loop,avatar,badge,"isDefault || favorite","Default bot","machine.pulseDefault?.id == bot.id"):
                self.assertIn(token,src)
            self.assertNotIn("featured",src)
            self.assertNotIn("96.dp",src)
            self.assertNotIn("size:96",src)

    def test_generate_now(self):
        for ui,model,chat in [(ios/"App/Pulse.swift",ios/"App/Pulse.swift",ios/"ViewModels/BotChat.swift"),
                              (android/"ui/PulseScreen.kt",android/"vm/Pulse.kt",android/"vm/BotChat.kt")]:
            for key in ("This space is empty","Generate now","Add interests","No matches","isSideChat","generateSpace","store.recover"):
                self.assertIn(key,ui.read_text())
            self.assertNotIn("when Hermes returns a matching section",ui.read_text())
            for key in ("oneTimePrompt","pendingSession","generatedAfter","generatedFor","errorText","isStreaming"):
                self.assertIn(key,model.read_text())
            for key in ("saveSpaceReply","spaceRequest","response_reused","interrupted","cacheID","oneTimePrompt"):
                self.assertIn(key,chat.read_text())
            self.assertNotIn("pulseSchedule",chat.read_text())
            self.assertNotIn("api/cron/jobs",chat.read_text())

    def test_space_research(self):
        for ui,model,chat in [(ios/"App/Pulse.swift",ios/"App/Pulse.swift",ios/"ViewModels/BotChat.swift"),
                              (android/"ui/PulseScreen.kt",android/"vm/Pulse.kt",android/"vm/BotChat.kt")]:
            for token in ("Generate again","Open generation chat","MarkdownText","Generate now always requests public research"):
                self.assertIn(token,ui.read_text())
            self.assertIn("let web = true" if ui.suffix==".swift" else "target.generateSpace(space,true)",ui.read_text())
            prompt=model.read_text()
            for token in ("Actively search the public web","interest feed","first edition","Markdown source link","Do not access private accounts","If public web tools are unavailable","matchesGenerationPrompt"):
                self.assertIn(token,prompt)
            self.assertIn("request.session" if chat.suffix==".swift" else "req.session",chat.read_text())
            self.assertIn("Save & start",ui.read_text())

    def test_full_page_spaces(self):
        root=(ios/"App/HermesApp.swift").read_text()
        self.assertNotIn(".sheet(item:$hub)",root)
        self.assertIn("PulseHub(request:request)",root)
        self.assertIn("current:hub",root)
        reader=(ios/"App/Pulse.swift").read_text()
        self.assertIn("List { readerSection }",reader)
        self.assertIn("MenuToggle(action:navigation.menu)",reader)
        drawer=(ios/"App/WorkspaceMenu.swift").read_text()
        self.assertIn("current?.bot?.id == bot.id && current?.spaceID == space.id",drawer)
        androidRoot=(android/"ui/Root.kt").read_text()
        self.assertIn("HubContent(page.start,page.botID,page.spaceID,menu,page)",androidRoot)
        self.assertIn("Nav.spacePage?.active == (bot.id to space.id)",(android/"ui/WorkspaceMenu.kt").read_text())
        self.assertIn('menuAction=if (page=="Reader") spaceMenu',(android/"ui/PulseScreen.kt").read_text())
        self.assertIn("spacePage = null",(android/"ui/Nav.kt").read_text())

    def test_space_storage(self):
        for model in [ios/"App/Pulse.swift",android/"vm/Pulse.kt"]:
            code=model.read_text()
            for field in ("archived","saved","icon","visible","07:30","## followed by"):
                self.assertIn(field,code)
            summary=next(line for line in code.splitlines() if "summary" in line and "Interests" in line)
            for field in ("archived","saved","icon"):
                self.assertNotIn(field,summary)

    def test_spaces_parity(self):
        for path in (ios / "App/Pulse.swift", android / "ui/PulseScreen.kt"):
            code = path.read_text()
            for label in ("Current space" if path.suffix == ".swift" else "Create space", "More like this",
                          "Stop tracking","Unapplied changes","Allow public web research","Include in daily briefing",
                          "Mark complete","Listen to briefing","Correct details","Snooze one day"):
                self.assertIn(label,code)
            self.assertIn("chat.draft",code)
            self.assertNotIn("chat.send(",code)

    def test_plan_controls_are_authenticated_and_revalidated(self):
        for view in (ios / "Views/ArtifactViews.swift", android / "ui/ArtifactViews.kt"):
            edit = view.read_text().split("editPlan(", 1)[-1]
            auth = edit.index("DeviceAuth.authenticate")
            pinned = edit.index("pinnedPlans(", auth)
            read = edit.index("source.readText(path)", pinned)
            write = edit.index("source.writeText(path, next)", read)
            for check in ("epoch", "isConnected", "f.binary", "f.truncated", "f.path", "expected", "PlanParser.compatible"):
                self.assertIn(check, edit[read:write])
            self.assertNotIn("approval.respond", edit[:write])

    def test_plan_profile_checks(self):
        for machine in (ios / "ViewModels/Machine.swift", android / "vm/Machine.kt"):
            section = machine.read_text().split("pinnedPlans(", 1)[1].split("installedSkills(", 1)[0]
            for check in ("isConnected", "/plans/PINNED", "f.binary", "f.truncated", "PlanParser.pinned",
                          "describe(bot)", '"plan-mode"', '"enabled"', "== true"):
                self.assertIn(check, section)

    def test_plan_source_integration(self):
        project = Path("ios/Hermes.xcodeproj/project.pbxproj").read_text()
        # Plans.swift is compiled by the iOS app AND the watch target (shared
        # Models); PlanViews.swift stays phone-only, so one target = 2 refs.
        for name, count in (("Plans.swift", 4), ("PlanViews.swift", 2)):
            self.assertEqual(project.count(name + " in Sources"), count)
        for model in (ios / "Models/Plans.swift", android / "model/Plans.kt"):
            source = model.read_text()
            self.assertNotIn("mazin", source.lower())
            for token in ("<!-- hermes-plan v1 -->", "subagent:", "needs-approval", "authenticated mobile app"):
                self.assertIn(token, source)

    def test_backup_exclusions(self):
        manifest = ET.parse(app / "AndroidManifest.xml").find("application")
        ns = "{http://schemas.android.com/apk/res/android}"
        self.assertEqual(manifest.get(ns + "allowBackup"), "false")
        self.assertEqual(manifest.get(ns + "dataExtractionRules"), "@xml/data_extraction_rules")
        config = ET.parse(app / "res/xml/data_extraction_rules.xml")
        for mode in ("cloud-backup", "device-transfer"):
            domains = {x.get("domain") for x in config.findall(mode + "/exclude") if x.get("path") == "."}
            self.assertTrue({"file", "sharedpref"} <= domains)

    def test_no_payload_diagnostics(self):
        for root, extension in [(ios, "*.swift"), (android, "*.kt")]:
            for path in root.rglob(extension):
                self.assertNotRegex(path.read_text(), r"Log\.(brief|rpc|chat)\(", str(path))

    def test_credential_storage(self):
        self.assertNotIn('getSharedPreferences("hermes.tokens.fallback"', (android / "core/ServerSettings.kt").read_text())
        self.assertIn("kSecAttrAccessibleWhenUnlockedThisDeviceOnly", (ios / "App/ServerSettings.swift").read_text())

    def test_release_settings(self):
        gradle = Path("android/app/build.gradle.kts").read_text()
        self.assertNotIn('signingConfigs.getByName("debug")', gradle)
        self.assertIn("isMinifyEnabled = true", gradle)
        info = plistlib.loads((ios / "Info.plist").read_bytes())
        self.assertEqual(info["CFBundleShortVersionString"], "$(MARKETING_VERSION)")

    def test_shared_browser_runtime(self):
        swift = (ios / "Views/BrowserAgent.swift").read_text()
        js = swift.split('static let core = #"""\n')[1].split('"""#')[0]
        self.assertEqual(js, (app / "assets/browser.js").read_text())
        self.assertIn("if (isSecret(f))", js)
        self.assertNotIn("addJavascriptInterface", (android / "ui/ChatBrowser.kt").read_text())

    def test_build_numbers(self):
        import re
        project = Path("ios/Hermes.xcodeproj/project.pbxproj").read_text()
        gradle = Path("android/app/build.gradle.kts").read_text()
        versions = set(re.findall(r"CURRENT_PROJECT_VERSION = (\d+);", project))
        self.assertEqual(versions, {re.search(r"versionCode = .*\?: (\d+)", gradle).group(1)})
        self.assertEqual(set(re.findall(r"MARKETING_VERSION = ([\d.]+);", project)),
                         {re.search(r'versionName = "([^"]+)"', gradle).group(1)})

    def test_sign_out_cache_boundary(self):
        for machine, chat, listing in [
            (ios / "ViewModels/Machine.swift", ios / "ViewModels/BotChat.swift", ios / "Views/ChatsView.swift"),
            (android / "vm/Machine.kt", android / "vm/BotChat.kt", android / "ui/ChatsScreen.kt"),
        ]:
            source = machine.read_text()
            logout = source.split(" signOut() {", 1)[1].split("\n    }", 1)[0]
            self.assertLess(logout.index("deleteCache()"), logout.index("cacheID ="))
            self.assertIn("fileCache.", logout)
            self.assertRegex(source, r"if .?isSignedIn.*restoreCache.*else.*deleteCache")
            self.assertRegex(source, r"ArtifactBook.forgetAll\((machineID: )?cacheID\)")
            self.assertIn("machine.cacheID", chat.read_text())
            self.assertRegex(listing.read_text(), r"machines.filter.*isSignedIn.*flatMap.*cachedChats")

    def test_lock_gate(self):
        swift = (ios / "App/HermesApp.swift").read_text()
        kotlin = (android / "MainActivity.kt").read_text()
        self.assertIn("if enabled && !unlocked", swift)
        self.assertIn("await DeviceAuth.authenticate", swift)
        self.assertRegex(swift, r"(?s)if next == .background.*unlocked = false")
        self.assertIn("if (AppLock.locked) UnlockScreen() else RootScreen()", kotlin)
        self.assertRegex(kotlin, r"(?s)override fun onStop\(\).*AppLock.background\(\)")
        self.assertIn("if (!DeviceAuth.authenticate", (android / "core/DeviceAuth.kt").read_text())

    def test_skill_scope(self):
        for path, selection, guard, call in [
            (ios / "Views/CapabilitiesView.swift", "selected.intersection(eligible)", "targets.contains(b.name)", "machine.installSkill("),
            (android / "ui/CapabilitiesScreen.kt", "selected.intersect(eligible)", "bot.name !in targets", "m.installSkill("),
        ]:
            source = path.read_text()
            self.assertIn(selection, source)
            self.assertIn("Already added", source)
            self.assertLess(source.index(guard), source.index(call))
            self.assertIn("installedByBot", source.split(guard)[1].split(call)[0])

    def test_session_only_models(self):
        # Android still speaks the legacy session-scoped `config.set` dialect;
        # iOS moved to the revision-fenced `session.mutate` (the gateway
        # refuses legacy `config.set` model writes there).
        kotlin = (android / "vm/BotChat.kt").read_text()
        method = kotlin.split(" switchModel(", 1)[1].split("    private ", 1)[0]
        for token in ['"config.set"', '"session_id"', '"scope"', '--session', '"reset"', '"confirm_expensive_model"', '"confirm_required"']:
            self.assertIn(token, method)
        self.assertNotIn("configure(", method)
        self.assertNotIn("--global", method)
        swift = (ios / "ViewModels/BotChat.swift").read_text()
        method = swift.split(" switchModel(", 1)[1].split("    private ", 1)[0]
        method += swift.split("func mutateSessionModel(", 1)[1].split("\n    private func", 1)[0]
        for token in ['"session.mutate"', '"session.resume"', '"session_id"', '"expected_revision"',
                      '"model": "reset"', '"confirmation_required"', '"confirm"']:
            self.assertIn(token, method)
        self.assertNotIn("configure(", method)
        self.assertNotIn("--global", method)

    def test_authority_prompt_fields(self):
        for f, legacy in [(ios/"ViewModels/Machine.swift", 'if !gateway.canonical'),
                          (android/"vm/Machine.kt", 'if (!gateway.canonical)')]:
            method=f.read_text().split("func respond(_ item:" if f.suffix==".swift" else "fun respond(item:",1)[1].split("companion object",1)[0]
            fields=method.split("var params:" if f.suffix==".swift" else "val params =",1)[1].split("gateway.request(",1)[0]
            import re
            keys=set(re.findall(r'"([a-z_]+)"',fields))
            self.assertEqual(keys,{"profile","session_id","prompt_id","execution_generation","choice","answer","request_id"})
            self.assertEqual(fields.count('"request_id"'),1)
            self.assertIn(legacy, next(line for line in fields.splitlines() if '"request_id"' in line))
            self.assertLess(method.index("sending"), method.index("DeviceAuth.authenticate"))
            self.assertLess(method.index("item.generation"),method.index("DeviceAuth.authenticate"))
            self.assertEqual(method.count("gateway.request("),1)
            self.assertIn("Delivery unconfirmed",method)
            self.assertIn("invalid_params",method)

    def test_shared_attention_queue(self):
        for root, ext in [(ios / "ViewModels", ".swift"), (android / "vm", ".kt")]:
            machine = (root / ("Machine" + ext)).read_text()
            chat = (root / ("BotChat" + ext)).read_text()
            router = (root / ("AppStore" + ext)).read_text()
            self.assertIn("machine.catchUp()", router)
            refresh = (ios / "App/Alerts.swift" if ext == ".swift" else android / "vm/Alerts.kt").read_text()
            self.assertIn("refreshApprovals()", refresh.split("catchUp()",1)[1])
            self.assertIn("m.track(req.method", router)
            self.assertIn("SecureRequest.methods", router)
            self.assertIn("attentionItem", chat)
            for token in ["approval.pending", "clarify.respond", "approval.respond", "item.deadline", "item.pid", "item.generation", "item.sid", "item.profile"]:
                self.assertIn(token, machine)
            self.assertNotIn("approval.respond", chat)

    def test_read_only_notification_probe(self):
        for path in [ios / "Views/SettingsView.swift", android / "vm/Machine.kt"]:
            probe = path.read_text().split("hermes-mobile-app-connector/pair", 1)[1][:500]
            self.assertIn("get", probe.lower())
            self.assertNotIn("post", probe.lower())
            self.assertNotIn("install_key", probe)

    def test_document_navigation_revokes_approval(self):
        agent = (ios / "Views/BrowserAgent.swift").read_text()
        self.assertIn("approvedRevision == model.pageRevision", agent)
        self.assertIn("didStartProvisionalNavigation", (ios / "Views/BrowserView.swift").read_text())
        browser = (android / "ui/ChatBrowser.kt").read_text()
        self.assertIn("state.stop()", browser.split("onPageStarted", 1)[1].split("onPageFinished", 1)[0])

    def test_notifications_and_link_routing(self):
        manifest = ET.parse(app / "AndroidManifest.xml")
        key = "{http://schemas.android.com/apk/res/android}"
        self.assertTrue(any(x.get(key+"name")=="android.permission.POST_NOTIFICATIONS" for x in manifest.findall("uses-permission")))
        service = next(x for x in manifest.findall("application/service") if x.get(key+"name").endswith(".PushService"))
        self.assertEqual(service.get(key+"exported"),"false")
        info = plistlib.loads((ios / "Info.plist").read_bytes())
        self.assertIn("remote-notification", info["UIBackgroundModes"])
        self.assertIn("Alerts.swift in Sources",Path("ios/Hermes.xcodeproj/project.pbxproj").read_text())
        for path in [ios / "App/Alerts.swift", android / "vm/Alerts.kt"]:
            source = path.read_text()
            for expected in ["canonicalResolvedID", "cachedChats", "resolveAlert", "binding", "thread", "refreshApprovals()", "refreshChats()"]:
                self.assertIn(expected,source)
            for forbidden in ["preview_key", "install_key", "approval.respond", "session.create"]:
                self.assertNotIn(forbidden,source)

    def test_signout_removes_alerts(self):
        for path in [ios / "ViewModels/Machine.swift", android / "vm/Machine.kt"]:
            logout = path.read_text().split(" signOut() {",1)[1].split("\n    }",1)[0]
            self.assertLess(logout.index("alerts.erase()"), logout.index("cacheID ="))

    def test_ios_sources_in_target(self):
        project = Path("ios/Hermes.xcodeproj/project.pbxproj").read_text()
        for name in ("BrowserAgent", "BrowserView", "Artifacts", "ArtifactViews"):
            self.assertIn(name + ".swift in Sources", project)


if __name__ == "__main__":
    unittest.main()
