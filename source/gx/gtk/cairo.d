/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/*
 * giD port of source/gx/gtk/cairo.d. The biggest translation so far, because
 * giD binds cairo procedurally rather than as GtkD's OO wrappers:
 *  - There is no ImageSurface class; image surfaces are plain cairo.surface.Surface
 *    created/queried via free functions in cairo.global (imageSurfaceCreate,
 *    imageSurfaceGetWidth/Height). Context is created via cairo.global.create.
 *  - cairo enums live in cairo.types and are PascalCase (Format.Argb32,
 *    Operator.Source, Filter.Bilinear, Extend.Repeat, Content.Color).
 *  - gdk<->cairo helpers are free functions in gdk.global (cairoSetSourcePixbuf,
 *    pixbufGetFromSurface).
 *  - cairo objects are reference-counted C objects behind GC-managed giD
 *    wrappers. Waiting for the GC to drop them leaks in practice; release them
 *    with releaseCairo() (see there).
 *  - gtk.Main.eventsPending/iterationDo -> gtk.global.eventsPending/mainIterationDo.
 *  - addOnDamage -> connectDamageEvent (bool delegate(EventExpose, Widget)).
 */
module gx.gtk.cairo;
import gx.gtk.events;

import std.algorithm;
import std.conv;
static if (__VERSION__ >= 2075) {
    import std.datetime.date;
    import std.datetime.stopwatch;
} else {
    import std.datetime;
}
import std.experimental.logger;

import cairo.context : Context;
import cairo.c.functions : cairo_get_source, cairo_get_target, cairo_pattern_set_extend,
    cairo_pattern_set_filter, cairo_surface_create_similar;
import cairo.c.types : cairo_t;
import cairo.surface : Surface;
import cairo.global : create, imageSurfaceCreate, imageSurfaceGetWidth, imageSurfaceGetHeight;
import cairo.types : Format, Operator, Filter, Extend, Content;

import gdk.global : cairoSetSourcePixbuf, pixbufGetFromSurface;
import gdk.window : Window;
import gdk.event_expose : EventExpose;

import gdkpixbuf.pixbuf : Pixbuf;

import gtk.container : Container;
import gtk.global : eventsPending, mainIterationDo;
import gtk.offscreen_window : OffscreenWindow;
import gtk.widget : Widget;

import gobject.boxed : Boxed;

import std.typecons : Yes;

/**
 * Drop a giD cairo wrapper's reference now instead of at the next GC cycle.
 *
 * giD wraps the cairo_t of every "draw" emission with cairo_reference(), and
 * the wrapper only gives that reference back when the D GC finalizes it. The
 * cairo_t keeps its target alive, and in GTK3 that is the frame's paint buffer:
 * on X11 a pixmap in the X server the size of the repainted area, about 7 MB
 * for a full HD window. The GC sees a wrapper of a few dozen bytes, so it has no
 * reason to run, and a terminal that redraws constantly piles up gigabytes in
 * the Xorg process.
 *
 * Every draw handler must therefore start with
 *     scope (exit) releaseCairo(cr);
 * and temporary contexts and surfaces must be released the same way. The
 * wrapper must not be used afterwards.
 *
 * Not for Context.getTarget() and Context.getSource(): cairo lends those, but
 * giD 0.9.13 wraps them as owned, so the wrapper drops a reference that was
 * never taken. Use createSimilarToTarget(), setSourceFilter() and
 * setSourceExtend() instead of calling them.
 */
void releaseCairo(Boxed wrapper) {
    // Qualified: inside a Widget subclass a bare destroy() is Widget.destroy().
    if (wrapper !is null) object.destroy(wrapper);
}

/// A new surface compatible with the context's target. Release it with releaseCairo().
Surface createSimilarToTarget(Context cr, Content content, int width, int height) {
    auto ptr = cairo_surface_create_similar(cairo_get_target(cast(cairo_t*) cr._cPtr), content, width, height);
    return ptr is null ? null : new Surface(cast(void*) ptr, Yes.Take);
}

unittest {
    import cairo.c.functions : cairo_surface_get_reference_count;
    import cairo.c.types : cairo_surface_t;

    // The context holds a reference to its target; releasing the wrapper must
    // give it back immediately, without a GC cycle.
    Surface surface = imageSurfaceCreate(Format.Argb32, 4, 4);
    auto ptr = cast(cairo_surface_t*) surface._cPtr;
    immutable before = cairo_surface_get_reference_count(ptr);
    Context cr = create(surface);
    assert(cairo_surface_get_reference_count(ptr) > before);
    releaseCairo(cr);
    assert(cairo_surface_get_reference_count(ptr) == before);
    releaseCairo(surface);
    releaseCairo(null);
}

Pixbuf getWidgetImage(Widget widget, double factor) {
    return getWidgetImage(widget, factor, widget.getAllocatedWidth(), widget.getAllocatedHeight());
}

// Added support for specifying width and height explicitly in cases
// where container has been realized but widget has not been, for example
// pages added to Notebook but never shown
Pixbuf getWidgetImage(Widget widget, double factor, int width, int height) {
    StopWatch sw = StopWatch(AutoStart.yes);
    scope (exit) {
        sw.stop();
        static if (__VERSION__ >= 2075) {
            tracef("Total time getting thumbnail: %d msecs", sw.peek.total!"msecs");
        }
    }
    if (widget.isDrawable()) {
        widget.queueDraw();
        static if (__VERSION__ >= 2075) {
            while (eventsPending() && sw.peek.total!"msecs"<100) {
                mainIterationDo(false);
            }
        } else {
            while (eventsPending() && sw.peek().msecs<100) {
                mainIterationDo(false);
            }
        }
        return getDrawableWidgetImage(widget, factor, width, height);
    } else {
        trace("Widget is not drawable, using OffscreenWindow for thumbnail");
        RenderWindow window = new RenderWindow();
        Container parent = cast(Container) widget.getParent();
        if (parent is null) {
            error("Parent is not a Container, cannot draw offscreen image");
            return null;
        }
        parent.remove(widget);
        window.add(widget);
        try {
            window.setDefaultSize(width, height);
            /*
            Need to process events here until Window is drawn. Use a timer as a
            guard so we don't get caught up in an infinite loop.
            */
            static if (__VERSION__ >= 2075) {
                while (!window.canDraw && eventsPending() && sw.peek.total!"msecs"<100) {
                    mainIterationDo(false);
                }
            } else {
                while (eventsPending() && sw.peek().msecs<100) {
                    mainIterationDo(false);
                }
            }
            // While we could call getPixBuf() on OffscreenWindow, drawing it
            // ourselves gives better results when dealing with transparency.
            Pixbuf pb = getDrawableWidgetImage(widget, factor, width, height);
            if (pb is null) {
                error("Pixbuf from renderwindow is null");
                return pb;
            }
            return pb;
        } finally {
            window.remove(widget);
            parent.add(widget);
            window.destroy();
            window = null;
        }
    }
}

enum ImageLayoutMode {SCALE, TILE, CENTER, STRETCH};

Surface renderImage(Pixbuf pb, bool alpha = false) {
    Format format = alpha ? Format.Argb32 : Format.Rgb24;
    Surface surface = imageSurfaceCreate(format, pb.getWidth(), pb.getHeight());
    Context cr = create(surface);
    scope (exit) releaseCairo(cr);
    cairoSetSourcePixbuf(cr, pb, 0, 0);
    cr.setOperator(Operator.Source);
    cr.paint();
    return surface;
}

/**
 * Renders an image onto an ImageSurface using different modes
 */
Surface renderImage(Pixbuf pbSource, int outputWidth, int outputHeight, ImageLayoutMode mode, bool alpha = false, Filter scaleMode = Filter.Bilinear) {
    Surface surface = renderImage(pbSource);
    scope (exit) releaseCairo(surface);
    return renderImage(surface, outputWidth, outputHeight, mode, alpha, scaleMode);
}

Surface renderImage(Surface isSource, int outputWidth, int outputHeight, ImageLayoutMode mode, bool alpha = false, Filter scaleMode = Filter.Bilinear) {
    Format format = alpha ? Format.Argb32 : Format.Rgb24;
    Surface surface = imageSurfaceCreate(format, outputWidth, outputHeight);
    Context cr = create(surface);
    scope (exit) releaseCairo(cr);
    if (alpha) {
        cr.setOperator(Operator.Source);
    }
    renderImage(cr, isSource, outputWidth, outputHeight, mode, scaleMode);
    return surface;
}

void renderImage(Context cr, Surface isSource, int outputWidth, int outputHeight, ImageLayoutMode mode, Filter scaleMode = Filter.Bilinear) {
    StopWatch sw = StopWatch(AutoStart.yes);
    scope (exit) {
        sw.stop();
        static if (__VERSION__ >= 2075) {
            tracef("Total time getting image: %d msecs", sw.peek.total!"msecs");
        }
    }
    int srcWidth = imageSurfaceGetWidth(isSource);
    int srcHeight = imageSurfaceGetHeight(isSource);
    final switch (mode) {
        case ImageLayoutMode.SCALE:
            double xScale = to!double(outputWidth) / to!double(srcWidth);
            double yScale = to!double(outputHeight) / to!double(srcHeight);
            double ratio = max(xScale, yScale);
            double xOffset = (outputWidth - (srcWidth * ratio)) / 2.0;
            double yOffset = (outputHeight - (srcHeight * ratio)) / 2.0;
            cr.translate(xOffset, yOffset);
            cr.scale(ratio, ratio);
            cr.setSourceSurface(isSource, 0, 0);
            setSourceFilter(cr, scaleMode);
            cr.paint();
            break;
        case ImageLayoutMode.TILE:
            cr.setSourceSurface(isSource, 0, 0);
            setSourceExtend(cr, Extend.Repeat);
            cr.paint();
            break;
        case ImageLayoutMode.CENTER:
            double x = (outputWidth - srcWidth)/2;
            double y = (outputHeight - srcHeight)/2;
            cr.translate(x,y);
            cr.setSourceSurface(isSource, 0, 0);
            cr.paint();
            break;
        case ImageLayoutMode.STRETCH:
            double xScale = to!double(outputWidth) / to!double(srcWidth);
            double yScale = to!double(outputHeight) / to!double(srcHeight);
            cr.scale(xScale, yScale);
            cr.setSourceSurface(isSource, 0, 0);
            setSourceFilter(cr, scaleMode);
            cr.paint();
            break;
    }
}

private:
void setSourceFilter(Context cr, Filter filter) {
    cairo_pattern_set_filter(cairo_get_source(cast(cairo_t*) cr._cPtr), filter);
}

void setSourceExtend(Context cr, Extend extend) {
    cairo_pattern_set_extend(cairo_get_source(cast(cairo_t*) cr._cPtr), extend);
}

Pixbuf getDrawableWidgetImage(Widget widget, double factor, int width, int height) {
    int w = width;
    int h = height;
    tracef("Original: %d, %d", w, h);
    int pw = to!int(w * factor);
    int ph = to!int(h * factor);
    tracef("Factor: %f, New: %d, %d", factor, pw, ph);

    Window window = widget.getWindow();
    Surface surface = window.createSimilarSurface(Content.Color, pw, ph);
    scope (exit) releaseCairo(surface);
    Context cr = create(surface);
    scope (exit) releaseCairo(cr);
    cr.scale(factor, factor);
    widget.draw(cr);
    Pixbuf pb = pixbufGetFromSurface(surface, 0, 0, pw, ph);
    return pb;
}

class RenderWindow: OffscreenWindow {
    bool _canDraw = false;

    bool onDamage(EventExpose, Widget) {
        trace("Damage event received");
        _canDraw = true;
        return false;
    }

public:
    this() {
        super();
        connectGdkEvent!EventExpose(this, "damage-event", &onDamage);
        show();
    }

    debug(Destructors) {
        ~this() {
            import std.stdio: writeln;
            writeln("******** RenderWindow Destructor");
        }
    }

    @property bool canDraw() {
        return _canDraw;
    }
}
