/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
/*
 * giD port of source/gx/ttyx/terminal/monitor.d. The original polled from a
 * thread of its own; see ProcessMonitor for why this one must not.
 */
module gx.ttyx.terminal.monitor;

import core.sys.posix.unistd;

import std.experimental.logger;

import glib.types : GPid = Pid;

import gx.i18n.l10n;
import gx.gtk.threads;

import gx.ttyx.common;
import gx.ttyx.constants;
import gx.ttyx.terminal.activeprocess;

import gx.util.proc : checkProcessTreeForRoot, isSSHProcess;

import gx.ttyx.application;

enum MonitorEventType {
    NONE,
    STARTED,
    CHANGED,
    FINISHED
};

/**
 * Detected properties of the active foreground process.
 * Extensible: add new fields here instead of growing the event signature.
 */
struct ProcessInfo {
    /// PID of the active foreground process
    pid_t pid;
    /// Process name (e.g. "ssh", "vim", "bash")
    string name;
    /// True if any process in the local tree has effective UID 0
    bool isRoot;
    /// True if the foreground process is an SSH-family command
    bool isSSH;
}

/**
 * Class that monitors processes to see if new child processes have been
 * started or finished and raises an event if detected.
 *
 * It polls from a main loop timer, not from a thread. Reading /proc allocates,
 * so with a thread most garbage collections started there, and a collection
 * runs the finalizers of whatever it frees: under giD those drop the last
 * reference to GTK widgets, which must happen on the main thread. The work is
 * a few small /proc reads for each terminal.
 */
class ProcessMonitor {
private:
    ProcessStatus[GPid] processes;
    bool polling = false;

    bool poll() {
        // Stop when there is nothing left to watch; addProcess() restarts it.
        if (processes.length == 0) {
            polling = false;
            return false;
        }
        // A copy, as a listener may add or remove a process
        foreach (process; processes.values) {
            if (process.update()) {
                onChildProcess.emit(MonitorEventType.STARTED, process.gpid, process.info);
            }
        }
        return true;
    }

    static ProcessMonitor _instance;

public:

    /**
     * Add a process for monitoring
     */
    void addProcess(GPid gpid) {
        if (gpid !in processes) {
            processes[gpid] = new ProcessStatus(gpid);
        }
        if (!polling) {
            polling = true;
            threadsAddTimeoutDelegate(POLL_INTERVAL_MS, &poll);
        }
    }

    /**
     * Remove a process for monitoring
     */
    void removeProcess(GPid gpid) {
        processes.remove(gpid);
    }

    /**
     * When a process changes inform children
     */
    GenericEvent!(MonitorEventType, GPid, ProcessInfo) onChildProcess;

    static @property ProcessMonitor instance() {
        if (!tilix.processMonitor) {
            warningf(_("Process monitoring is not enabled, this should never be called"));
        }
        if (_instance is null) {
            _instance = new ProcessMonitor();
        }
        return _instance;
    }
}

private:

/// Time between checks.
enum POLL_INTERVAL_MS = 300;

/**
 * The last known foreground process of a single terminal
 */
class ProcessStatus {
    /// The terminal's shell
    GPid gpid;
    /// What runs in front of it; pid is -1 while the shell itself does
    ProcessInfo info = ProcessInfo(-1, "", false, false);

    this(GPid gpid) {
        this.gpid = gpid;
    }

    /**
     * Query only the foreground process instead of scanning all PIDs on the
     * system.
     *
     * Returns: true if anything changed since the last time.
     */
    bool update() {
        ProcessInfo current = ProcessInfo(-1, "", false, false);
        auto fg = getForegroundProcess(gpid);
        if (fg.isValid()) {
            current = ProcessInfo(fg.pid, fg.name, checkProcessTreeForRoot(fg.pid), isSSHProcess(fg.name));
        }
        // The name alone does not count, as before: it changes on exec
        bool changed = current.pid != info.pid
                || current.isRoot != info.isRoot
                || current.isSSH != info.isSSH;
        if (changed) info = current;
        return changed;
    }
}

// -- Unit tests --

unittest {
    // ProcessInfo struct construction
    auto info = ProcessInfo(42, "ssh", false, true);
    assert(info.pid == 42);
    assert(info.name == "ssh");
    assert(!info.isRoot);
    assert(info.isSSH);
}

unittest {
    // Nothing runs in front of init, so there is nothing to report
    auto status = new ProcessStatus(1);
    assert(!status.update());
    assert(status.info.pid == -1);
}

unittest {
    // Polling ends once the last process is gone, and removing one that is
    // not monitored is harmless
    ProcessMonitor monitor = new ProcessMonitor();
    monitor.removeProcess(1);
    monitor.processes[1] = new ProcessStatus(1);
    monitor.polling = true;
    assert(monitor.poll());
    monitor.removeProcess(1);
    assert(!monitor.poll());
    assert(!monitor.polling);
}

unittest {
    // SSH precedence over root: when isSSH is true, root should be
    // suppressed in the UI. This mirrors the logic in terminal.d's
    // updateIndicators method.
    auto sshAsRoot = ProcessInfo(1, "ssh", true, true);
    bool showSSH = sshAsRoot.isSSH;
    bool showRoot = !sshAsRoot.isSSH && sshAsRoot.isRoot;
    assert(showSSH);
    assert(!showRoot);  // root suppressed when SSH is active

    auto rootOnly = ProcessInfo(2, "sudo", true, false);
    showSSH = rootOnly.isSSH;
    showRoot = !rootOnly.isSSH && rootOnly.isRoot;
    assert(!showSSH);
    assert(showRoot);

    auto plainProcess = ProcessInfo(3, "vim", false, false);
    showSSH = plainProcess.isSSH;
    showRoot = !plainProcess.isSSH && plainProcess.isRoot;
    assert(!showSSH);
    assert(!showRoot);
}
