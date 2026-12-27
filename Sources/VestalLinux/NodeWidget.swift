#if os(Linux)
import CGtk4
import Foundation
import VestalCore

// MARK: - VestalNode widget
//
// Every render-model node is one `VestalNode`, a minimal GtkWidget subclass
// registered here. Its size_allocate and snapshot vfuncs call the Swift
// `NodeView` attached to it, which implements the layout rules and draws
// backgrounds, borders, bars, rings, sparklines, dividers and icon glyphs.
// It measures 0 by 0, GtkWidget's default: a NodeView asks its children for
// their sizes itself. Text is a GtkLabel child of its node.
//
// Ownership: the widget holds a strong reference to its NodeView (object
// qdata, released when the widget is finalized); a NodeView points back at
// its widget without a reference. GTK owns the widgets through the widget
// tree, so dropping a subtree is `gtk_widget_unparent` on its root.

enum NodeWidget {
    /// The `VestalNode` GType, registered on first use.
    static let type: GType = {
        var info = GTypeInfo(
            class_size: guint16(MemoryLayout<GtkWidgetClass>.size),
            base_init: nil,
            base_finalize: nil,
            class_init: { klass, _ in NodeWidget.classInit(klass) },
            class_finalize: nil,
            class_data: nil,
            instance_size: guint16(MemoryLayout<GtkWidget>.size),
            n_preallocs: 0,
            instance_init: nil,
            value_table: nil)
        return g_type_register_static(gtk_widget_get_type(), "VestalNode", &info, GTypeFlags(rawValue: 0))
    }()

    private static let quark: GQuark = g_quark_from_static_string("vestal-node-view")
    private static var parentObjectClass: UnsafeMutablePointer<GObjectClass>?

    /// A new, floating VestalNode owned by `view`.
    static func make(for view: NodeView) -> WidgetPtr {
        let object = g_object_new_with_properties(type, 0, nil, nil)!
        let widget: WidgetPtr = cast(object)
        g_object_set_qdata_full(object, quark, Unmanaged.passRetained(view).toOpaque(), releaseBox)
        return widget
    }

    /// The NodeView of a VestalNode.
    static func view(of widget: UnsafeMutableRawPointer?) -> NodeView? {
        guard let widget, let data = g_object_get_qdata(cast(widget), quark) else { return nil }
        return Unmanaged<NodeView>.fromOpaque(data).takeUnretainedValue()
    }

    private static func classInit(_ klass: gpointer?) {
        let widgetClass: UnsafeMutablePointer<GtkWidgetClass> = cast(klass)
        parentObjectClass = cast(g_type_class_peek_parent(klass))

        widgetClass.pointee.parent_class.dispose = { object in
            // Children go with their parent (GTK doesn't do this for
            // subclasses of GtkWidget).
            let widget: WidgetPtr = cast(object)
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                child = gtk_widget_get_next_sibling(current)
                gtk_widget_unparent(current)
            }
            NodeWidget.parentObjectClass?.pointee.dispose?(object)
        }
        widgetClass.pointee.size_allocate = { widget, width, height, _ in
            NodeWidget.view(of: widget)?.allocate(width: Double(width), height: Double(height))
        }
        widgetClass.pointee.snapshot = { widget, snapshot in
            guard let widget, let snapshot else { return }
            NodeWidget.view(of: widget)?.snapshot(snapshot)
        }
        gtk_widget_class_set_css_name(widgetClass, "vestal-node")
    }
}

struct Rect {
    var x: Double, y: Double, width: Double, height: Double

    static let zero = Rect(x: 0, y: 0, width: 0, height: 0)

    var graphene: graphene_rect_t {
        graphene_rect_t(origin: graphene_point_t(x: Float(x), y: Float(y)),
                        size: graphene_size_t(width: Float(width), height: Float(height)))
    }

    func inset(_ p: RenderInsets) -> Rect {
        Rect(x: x + p.left, y: y + p.top, width: max(0, width - p.horizontal), height: max(0, height - p.vertical))
    }
}

/// Allocates `child` at `frame` in its parent's coordinates. Edges are
/// rounded independently so rounding never accumulates along a stack; the
/// size is at least the child's minimum, which only a label has, so GTK never
/// sees it underallocated (content that doesn't fit overflows). `scale`
/// shrinks what is drawn and clicked towards the frame's top left corner.
func place(_ child: WidgetPtr, _ frame: Rect, scale: Double = 1) {
    var minW: Int32 = 0, minH: Int32 = 0
    gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minW, nil, nil, nil)
    let x0 = frame.x.rounded(), y0 = frame.y.rounded()
    var width = pixels((frame.x + frame.width).rounded() - x0)
    width = max(width, minW)
    gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, width, &minH, nil, nil, nil)
    var height = pixels((frame.y + frame.height).rounded() - y0)
    height = max(height, minH)
    var origin = graphene_point_t(x: Float(pixels(x0)), y: Float(pixels(y0)))
    var transform = gsk_transform_translate(nil, &origin)
    if scale != 1 { transform = gsk_transform_scale(transform, Float(scale), Float(scale)) }
    gtk_widget_allocate(child, width, height, -1, transform)
}

/// A size or position in whole logical pixels for GTK: non-finite values
/// are 0, and huge ones are clamped (a model may say `"width": 1e100`).
func pixels(_ value: Double) -> Int32 {
    guard value.isFinite else { return 0 }
    return Int32(max(-1_000_000, min(1_000_000, value)))
}

/// Natural width of a label.
func naturalWidth(_ widget: WidgetPtr) -> Double {
    var minimum: Int32 = 0, natural: Int32 = 0
    gtk_widget_measure(widget, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    return Double(max(minimum, natural))
}

func minimumWidth(_ widget: WidgetPtr) -> Double {
    var minimum: Int32 = 0
    gtk_widget_measure(widget, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, nil, nil, nil)
    return Double(minimum)
}

/// Natural height of a label for a width, and its baseline.
func naturalHeight(_ widget: WidgetPtr, forWidth width: Double) -> (height: Double, baseline: Double?) {
    var minimum: Int32 = 0, natural: Int32 = 0, minBase: Int32 = -1, natBase: Int32 = -1
    gtk_widget_measure(widget, GTK_ORIENTATION_VERTICAL, pixels(width.rounded()), &minimum, &natural, &minBase, &natBase)
    return (Double(max(minimum, natural)), natBase >= 0 ? Double(natBase) : nil)
}
#endif
