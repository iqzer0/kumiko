/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.gtk.collect;

import core.memory : GC;

import glib.global : timeoutAdd;
import glib.types : PRIORITY_DEFAULT;

/**
 * Collect garbage shortly, once for everything closed in the meantime.
 *
 * Kumiko allocates so little that a collection may not come for hours. Until
 * then what was closed keeps its memory and open files, because the D wrappers
 * hold the last references to it. It takes a few milliseconds.
 */
void collectLater() {
    if (pending) return;
    pending = true;
    timeoutAdd(PRIORITY_DEFAULT, 500, delegate bool() {
        pending = false;
        GC.collect();
        // For what was referenced by a GObject that the first one released
        GC.collect();
        return false;
    });
}

private:

bool pending = false;
