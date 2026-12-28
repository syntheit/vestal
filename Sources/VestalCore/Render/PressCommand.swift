import Foundation

// MARK: - vestal press
//
// The key goes to the running instance, as if typed on the dashboard.
// `--dry-run` works here, without an instance: it renders the view (the
// data modes), presses `--press` keys first, then says what the
// key is bound to (popup keys first, then the view) and what the action would do. Nothing
// runs: no `command` source (whatever the config), and no action.
//
// Exit: 0; 1 not running, hidden, or no binding; 2 usage; 4
// unknown view.

public enum PressCommand {
    public typealias Output = ConfigCommands.Output

    static let syntax = CommandSyntax(
        usage: """
            usage: vestal press <key>
                   vestal press <key> --dry-run [--json] [--view <name>] [--press <key>]... [--config <path>|-]
                                      [--cached|--fetch|--data <dir>] [--at <time>] [--allow-commands] [--no-network]
                                      [--timeout <duration>]
            """,
        operands: 1, flags: RenderCommands.dataFlags.union(["dry-run", "json"]), values: RenderCommands.dataValues)

    public static func run(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = CommandRunner.homeDirectory(),
        platform: SourcePlatform,
        client: RenderCommands.Client
    ) -> Output {
        let key: String, options: RenderCommands.Options, dryRun: Bool
        do throws(CLIError) {
            let given = try syntax.read(arguments)
            key = given.operands.first ?? ""
            options = try RenderCommands.Options(given)
            dryRun = given.has("dry-run")
            if key.isEmpty { throw CLIError("press needs a key") }
            if !dryRun, !given.options.isEmpty { throw CLIError("only --dry-run takes options") }
        } catch { return syntax.failure(error, arguments) }
        guard dryRun else {
            var request = IPCRequest(.press)
            request.key = key
            do {
                let response = try client(request)
                return response.ok
                    ? Output(status: 0)
                    : Output(status: 1, stderr: "vestal: \(response.error ?? "press failed")\n")
            } catch IPCError.notRunning {
                return Output(status: 1, stderr: "vestal: not running (--dry-run works without an instance)\n")
            } catch {
                return Output(status: 1, stderr: "vestal: \(error)\n")
            }
        }

        let normalized = RenderKeyMap.normalize(key)
        var outcome: (view: String, binding: RenderKeyBinding?, does: [String]) = ("", nil, [])
        let notes: String
        switch RenderCommands.prepare(options, local: true, runsNothing: true, environment: environment, home: home,
                                      platform: platform, client: client, then: { session, data, now in
                                          outcome = (session.view, session.binding(for: normalized), [])
                                          let popupBefore = session.popupShows
                                          outcome.does = session.key(normalized, data: data, now: now).map {
                                              describe($0, session: session, popupBefore: popupBefore)
                                          }
                                          let reads = session.actionReads
                                          guard reads.contains("*"), let action = outcome.binding?.action else { return reads }
                                          return reads.union(TreeReaders.reads(["action": action], model: session.model))
                                      }) {
        case .failure(let failure): return failure.output
        case .success(let prepared): notes = prepared.notes
        }
        guard let binding = outcome.binding else {
            let text = "key \(normalized): not bound in view \(outcome.view)\n"
            return options.json ? Output(status: 1, stdout: AnyJSON.object(["key": .string(normalized), "binding": .null]).canonicalText() + "\n",
                                 stderr: notes)
                        : Output(status: 1, stdout: text, stderr: notes)
        }
        let described = outcome.does
        if options.json {
            var bound: [String: AnyJSON] = ["level": .string(binding.level), "action": binding.action]
            bound["id"] = binding.id.map(AnyJSON.string)
            let object: [String: AnyJSON] = ["key": .string(normalized), "binding": .object(bound),
                                             "does": .array(described.map(AnyJSON.string))]
            return Output(status: 0, stdout: AnyJSON.object(object).canonicalText() + "\n", stderr: notes)
        }
        var lines = ["key: \(normalized)",
                     "binding: \(binding.level)" + (binding.id.map { " \($0)" } ?? ""),
                     "action: \(binding.action.canonicalText())"]
        lines += described.map { "does: \($0)" }
        if described.isEmpty { lines.append("does: nothing") }
        return Output(status: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: notes)
    }

    private static func after(_ refreshAfter: [String], _ optimistic: JQValue?, _ source: String?) -> String {
        (optimistic == nil ? "" : source.map { ", optimistic update of \($0)" } ?? "")
            + (refreshAfter.isEmpty ? "" : ", then refresh \(refreshAfter.joined(separator: ", "))")
    }

    /// One effect in words.
    static func describe(_ effect: RenderActionEffect, session: RenderSession, popupBefore: Bool) -> String {
        switch effect {
        case .run(let argv, let env, let timeout, let refreshAfter, let optimistic, let source):
            var text = "run \(AnyJSON.array(argv.map(AnyJSON.string)).canonicalText())"
            if !env.isEmpty { text += " with env \(env.keys.sorted().joined(separator: ", "))" }
            text += ", timeout \(Int(min(timeout ?? RenderActionRunner.defaultTimeout, 1e9)))s"
            return text + after(refreshAfter, optimistic, source)
        case .request(let request, let refreshAfter, let optimistic, let source):
            return "request \(request.summary), timeout \(Int(min(request.source.timeoutSeconds, 1e9)))s" + after(refreshAfter, optimistic, source)
        case .requestRefused(let reason): return "refuse to send a request (\(reason))"
        case .open(let target): return "open \(target)"
        case .openRefused(let target): return "refuse to open \(target) (data-derived, not http, https or mailto)"
        case .copy(let text): return "copy \(AnyJSON.string(text).canonicalText())"
        case .refresh(let names): return "refresh \(names.isEmpty ? "nothing (no source)" : names.joined(separator: ", "))"
        case .media(let command, let source): return "media \(command)" + (source.map { " on \($0)" } ?? "")
        case .audio(let command, _): return "audio \(command)"
        case .timer(let command, _): return "timer \(command)"
        case .toggleTodo(let path, let line, _, _, let done, _): return "\(done ? "tick off" : "untick") line \(line) of \(path)"
        case .toggleHabit(let name, let date, let done, let path, _):
            return "\(done ? "mark" : "clear") \(date) for \(AnyJSON.quoted(name)) in \(path ?? "no file")"
        case .hide: return "hide the dashboard"
        case .selected(let id): return "select \(id)"
        case .changed:
            if let asked = session.asked {
                return "ask \(AnyJSON.string(asked.text).canonicalText()), and on enter \(asked.does.joined(separator: ", then "))"
            }
            if let popup = session.popup {
                let own = ["vestal.info": "open the info popup", "vestal.keys": "open the list of keys"]
                return session.builtInPopup.flatMap { own[$0] } ?? "open a popup (width \(VestalFunctions.fmtWhole(popup.width)))" + (popupBefore ? ", replacing the open one" : "")
            }
            return popupBefore ? "close the popup" + ", view \(session.view)" : "show view \(session.view)"
        }
    }
}
