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
 *
 * Widget snapshotting (getWidgetImage and the offscreen RenderWindow) moved to
 * gx.gtk.widgetimage during the GTK4 port. It shared nothing with these
 * functions but every GTK3-only API in the module, so keeping them together
 * blocked callers that only compose images — gx.ttyx.application among them —
 * on a rewrite they have no stake in. What remains here uses only cairo and
 * GdkPixbuf and is GTK4-clean as-is.
 */
module gx.gtk.cairo;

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

import gdk.global : cairoSetSourcePixbuf;

import gdkpixbuf.pixbuf : Pixbuf;

import gobject.boxed : Boxed;

import std.typecons : Yes;

/**
 * Drop a giD cairo wrapper's reference now instead of at the next GC cycle.
 *
 * giD wraps the cairo_t it hands to a draw callback with cairo_reference(), and
 * the wrapper only gives that reference back when the D GC finalizes it. The
 * cairo_t keeps its target surface alive, and the GC sees a wrapper of a few
 * dozen bytes, so it has no reason to run. The GTK3 build piled up gigabytes of
 * window-sized pixmaps in Xorg that way. GTK4 paints widgets through
 * GtkSnapshot, which leaves DrawingArea draw functions exposed to the same
 * problem on a smaller scale.
 *
 * Every draw function must therefore start with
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
