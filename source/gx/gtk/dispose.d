/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/*
 * Freeing closed widgets under giD and GTK4.
 *
 * A giD wrapper holds the delegates connected to its signals, and is itself
 * kept alive for as long as GTK refers to the object. Delegates usually refer
 * to whatever owns the widget, so an object that connects to its own child
 * widgets, event controllers or actions is part of a reference cycle that runs
 * through C, where the D garbage collector cannot see it: it is never freed.
 * On GTK3 gtk_widget_destroy() broke those cycles by disconnecting everything
 * below the widget. GTK4 has no such call.
 */
module gx.gtk.dispose;

import core.memory : GC;

import gio.c.functions : g_list_model_get_item, g_list_model_get_n_items;
import gio.simple_action_group : SimpleActionGroup;
import glib.global : timeoutAdd;
import glib.types : PRIORITY_DEFAULT;
import gobject.c.functions : g_object_get_qdata, g_object_unref, g_signal_handler_disconnect, g_signal_handler_is_connected;
import gobject.c.types : GObject;
import gobject.object : gidObjectQuark, ObjectWrap;
import gtk.c.functions : gtk_widget_get_first_child, gtk_widget_get_next_sibling, gtk_widget_observe_controllers;
import gtk.c.types : GtkWidget;
import gtk.widget : Widget;

/**
 * Disconnect every D delegate from a widget, its event controllers, and all
 * widgets below it. For something that has been closed and will not be used
 * again; handlers that GTK connected itself are left alone.
 */
void disconnectTree(Widget root) {
    if (root !is null) disconnectTree(cast(GtkWidget*) root._cPtr);
}

/// Disconnect every D delegate from the actions of a group.
void disconnectActions(SimpleActionGroup group) {
    if (group is null) return;
    foreach (name; group.listActions()) {
        disconnectAll(cast(ObjectWrap) group.lookupAction(name));
    }
}

/// Disconnect every D delegate from a single object.
void disconnectAll(ObjectWrap object) {
    if (object is null) return;
    GObject* instance = cast(GObject*) object._cPtr;
    foreach (id; object.signalClosures.keys) {
        if (g_signal_handler_is_connected(instance, id)) g_signal_handler_disconnect(instance, id);
    }
    object.signalClosures = null;
}

/**
 * Collect garbage shortly, once for everything closed in the meantime.
 *
 * Kumiko allocates so little that a collection may not come for hours, and a
 * closed terminal keeps its pty and its scrollback files open until then. It
 * takes a few milliseconds.
 */
void collectLater() {
    if (collectPending) return;
    collectPending = true;
    timeoutAdd(PRIORITY_DEFAULT, 500, delegate bool() {
        collectPending = false;
        GC.collect();
        // For what was referenced by a GObject that the first one released
        GC.collect();
        return false;
    });
}

private:

bool collectPending = false;

void disconnectTree(GtkWidget* widget) {
    disconnectAll(wrapperOf(widget));
    auto controllers = gtk_widget_observe_controllers(widget);
    foreach (i; 0 .. g_list_model_get_n_items(controllers)) {
        void* controller = g_list_model_get_item(controllers, i);
        disconnectAll(wrapperOf(controller));
        g_object_unref(cast(GObject*) controller);
    }
    g_object_unref(cast(GObject*) controllers);
    for (auto child = gtk_widget_get_first_child(widget); child !is null; child = gtk_widget_get_next_sibling(child)) {
        disconnectTree(child);
    }
}

/// The D wrapper of an object, or null for one that D code never touched.
ObjectWrap wrapperOf(void* object) {
    return cast(ObjectWrap) g_object_get_qdata(cast(GObject*) object, gidObjectQuark);
}
