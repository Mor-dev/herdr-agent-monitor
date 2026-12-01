import QtQuick
import Quickshell
import qs.Common
import qs.Widgets
import qs.Modules.Plugins
import qs.DCommon.Widgets

PluginComponent {
    id: root
    property var popoutService: null

    // Fully self-contained -- calls the `herdr` and `hc` CLIs directly (no rofi_plus/personal-
    // script dependency), so this is safe to publish/install standalone. Scoped to
    // this machine's single local herdr session (whichever `herdr agent list --json`
    // targets with no --session/HERDR_SOCKET_PATH given) -- not multi-session-aware
    // like rofi_plus's own herdrSessions widget, since env-var injection isn't exposed
    // through Proc.qml's runCommand() wrapper. Good enough for the common case (one
    // herdr instance running); extend later if multi-session turns out to matter.
    // Agent list, failure count and last-poll time are shared across every bar
    // instance (one per monitor), so only one instance actually spawns
    // `herdr agent list` per interval and the rest reuse its result.
    PluginGlobalVar {
        id: sharedAgents
        varName: "agents"
        defaultValue: []
    }
    PluginGlobalVar {
        id: sharedFailures
        varName: "consecutiveFailures"
        defaultValue: 0
    }
    PluginGlobalVar {
        id: sharedLastPoll
        varName: "lastPollMs"
        defaultValue: 0
    }

    readonly property var agents: sharedAgents.value

    // Proc is a pragma Singleton shared across every bar/screen instance, and its
    // debounce registry is keyed by the id passed to runCommand -- a fixed string
    // would let two instances (e.g. one per monitor) silently clobber each other's
    // callback (confirmed as a real bug elsewhere in this project's other herdr
    // widget -- see rofi_plus's CLAUDE.md). Random per-instance id sidesteps it.
    readonly property string instanceId: Math.random().toString(36).slice(2)

    // Ordering is a judgment call, not something herdr's docs define: "blocked"
    // (waiting on you -- e.g. a permission prompt) and "idle" (finished, no next
    // instruction yet) both plausibly need attention sooner than "working" (busy,
    // nothing to do yet), so they sort first. Adjust if it doesn't match how these
    // states actually feel in practice.
    function statusPriority(st) {
        switch (st) {
        case "blocked": return 0;
        case "idle": return 1;
        case "unknown": return 2;
        case "working": return 3;
        case "done": return 4;
        default: return 5;
        }
    }

    function statusColor(st) {
        switch (st) {
        case "blocked": return Theme.error;
        case "idle": return Theme.warning;
        case "working": return Theme.primary;
        case "done": return Theme.success;
        default: return Theme.surfaceText;
        }
    }

    function statusIcon(st) {
        switch (st) {
        case "blocked": return "warning";
        case "idle": return "pause_circle";
        case "working": return "bolt";
        case "done": return "check_circle";
        default: return "help";
        }
    }

    function shortCwd(cwd) {
        const home = Quickshell.env("HOME") || "";
        return (home && cwd && cwd.indexOf(home) === 0) ? "~" + cwd.slice(home.length) : (cwd || "");
    }

    readonly property var sortedAgents: {
        const list = root.agents.slice();
        list.sort((a, b) => statusPriority(a.agent_status) - statusPriority(b.agent_status));
        return list;
    }

    // Neutral with no agents, primary (like other "active" bar pills) once any exist,
    // and error only when one is blocked waiting on you. Idle agents are the normal
    // state, so they deliberately don't get the warning color here.
    readonly property color barIconColor: {
        if (root.agents.length === 0)
            return Theme.widgetIconColor;
        if (root.agents.some(a => a.agent_status === "blocked"))
            return Theme.error;
        return Theme.primary;
    }

    // Backs off when `herdr` is missing/not running so a dead binary doesn't get
    // re-spawned forever at the base rate -- doubles the poll interval per
    // consecutive failure, capped at maxIntervalMs, and resets to baseIntervalMs
    // the moment a call succeeds again.
    readonly property int baseIntervalMs: 5000
    readonly property int maxIntervalMs: 60000
    readonly property int maxBackoffSteps: 4
    readonly property int currentIntervalMs: Math.min(baseIntervalMs * Math.pow(2, sharedFailures.value), maxIntervalMs)

    function recordFailure() {
        sharedAgents.set([]);
        sharedFailures.set(Math.min(sharedFailures.value + 1, root.maxBackoffSteps));
    }

    function maybeRefresh() {
        // 500 ms slack so this instance's own timer jitter doesn't make it skip itself.
        const now = Date.now();
        if (now - sharedLastPoll.value < root.currentIntervalMs - 500)
            return;
        sharedLastPoll.set(now);
        root.refresh();
    }

    // Both parsers return null on failure so refresh() can tell "answered with no
    // agents" apart from "not running".
    function parseHerdr(stdout) {
        try {
            const data = JSON.parse(stdout);
            return ((data.result && data.result.agents) || []).map(a => Object.assign({ backend: "herdr" }, a));
        } catch (e) {
            return null;
        }
    }

    // The Herdr desktop app runs its terminals in herdr-core (`hc`). A terminal is an
    // agent only when its program reports a status; plain shells have none.
    // Mapped onto `herdr agent list`'s field names so the UI handles both alike.
    function parseHc(stdout) {
        try {
            const data = JSON.parse(stdout);
            return (data.terminals || []).filter(t => t.status).map(t => ({
                backend: "hc",
                pane_id: t.address,
                agent: t.agent,
                agent_status: t.status,
                cwd: t.cwd,
                terminal_title_stripped: t.where
            }));
        } catch (e) {
            return null;
        }
    }

    // Queries both herdr (the terminal multiplexer) and the Herdr desktop app, and
    // merges whichever answers -- people may run either or both. It only counts
    // as a failure for backoff when neither does.
    function refresh() {
        Proc.runCommand("herdrAgentMonitor.hc." + root.instanceId, ["hc", "ls", "--json"], (hcOut, hcExit) => {
            const hcAgents = hcExit === 0 ? root.parseHc(hcOut) : null;
            // `herdr agent list` has no --json flag of its own (its help text lists no options at
            // all, unlike `session list`) -- JSON is its unconditional default output. Passing --json
            // anyway worked inconsistently in testing (succeeded once, then failed with a usage error
            // on an identical later call, cause not pinned down) -- dropping the flag entirely is the
            // resilient fix regardless of why, since the bare command reliably returns the same JSON.
            Proc.runCommand("herdrAgentMonitor.refresh." + root.instanceId, ["herdr", "agent", "list"], (stdout, exitCode) => {
                const herdrAgents = exitCode === 0 ? root.parseHerdr(stdout) : null;
                if (hcAgents === null && herdrAgents === null) {
                    root.recordFailure();
                    return;
                }
                sharedAgents.set((hcAgents || []).concat(herdrAgents || []));
                sharedFailures.set(0);
            });
        });
    }

    function focusAgent(agent) {
        if (agent.backend === "hc")
            Quickshell.execDetached(["herdr-app", "do", "agent.focus", "--terminal", agent.pane_id]);
        else
            Quickshell.execDetached(["herdr", "agent", "focus", agent.pane_id]);
    }

    Timer {
        interval: root.currentIntervalMs
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.maybeRefresh()
    }

    popoutWidth: 340
    popoutHeight: 320

    horizontalBarPill: Component {
        Row {
            spacing: Theme.spacingS

            DIcon {
                name: "smart_toy"
                color: root.barIconColor
                size: Theme.barIconSize(root.barThickness, -4)
                anchors.verticalCenter: parent.verticalCenter
            }

            StyledText {
                text: root.agents.length.toString()
                color: Theme.surfaceText
                font.pixelSize: Theme.barTextSize(root.barThickness)
                anchors.verticalCenter: parent.verticalCenter
                visible: root.agents.length > 0
            }
        }
    }

    verticalBarPill: Component {
        Column {
            spacing: Theme.spacingXS

            DIcon {
                name: "smart_toy"
                color: root.barIconColor
                size: Theme.barIconSize(root.barThickness, -4)
                anchors.horizontalCenter: parent.horizontalCenter
            }

            StyledText {
                text: root.agents.length.toString()
                color: Theme.surfaceText
                font.pixelSize: Theme.barTextSize(root.barThickness)
                anchors.horizontalCenter: parent.horizontalCenter
                visible: root.agents.length > 0
            }
        }
    }

    popoutContent: Component {
        PopoutComponent {
            id: popout
            headerText: "herdr Agents"
            detailsText: root.agents.length + " active"
            showCloseButton: true

            Column {
                width: parent.width
                spacing: Theme.spacingS

                StyledText {
                    visible: root.agents.length === 0
                    text: "No active agents"
                    color: Theme.surfaceText
                    font.pixelSize: Theme.fontSizeMedium
                }

                Repeater {
                    model: root.sortedAgents

                    delegate: StyledRect {
                        width: parent.width
                        height: row.implicitHeight + Theme.spacingM * 2
                        radius: Theme.cornerRadius
                        color: rowMouse.containsMouse ? Theme.surfaceContainerHighest : Theme.surfaceContainer

                        Row {
                            id: row
                            anchors.left: parent.left
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            anchors.margins: Theme.spacingM
                            spacing: Theme.spacingS

                            DIcon {
                                id: statusIconItem
                                name: root.statusIcon(modelData.agent_status)
                                color: root.statusColor(modelData.agent_status)
                                size: Theme.iconSizeSmall
                                anchors.verticalCenter: parent.verticalCenter
                            }

                            Column {
                                width: row.width - statusIconItem.width - row.spacing
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 2

                                StyledText {
                                    width: parent.width
                                    elide: Text.ElideRight
                                    text: modelData.terminal_title_stripped || modelData.agent
                                    color: Theme.surfaceText
                                    font.pixelSize: Theme.fontSizeMedium
                                }

                                StyledText {
                                    width: parent.width
                                    elide: Text.ElideMiddle
                                    text: root.shortCwd(modelData.cwd) + "  ·  " + modelData.agent_status
                                    color: Theme.surfaceText
                                    opacity: 0.7
                                    font.pixelSize: Theme.fontSizeSmall
                                }
                            }
                        }

                        MouseArea {
                            id: rowMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            onClicked: {
                                root.focusAgent(modelData);
                                popout.closePopout();
                            }
                        }
                    }
                }
            }
        }
    }
}
