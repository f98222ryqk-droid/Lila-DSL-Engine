//! Slice A12.3: typed host surface for the Turbo Rush JS lowering.
//!
//! Every host call in the page script is resolved at lowering time to one of
//! these typed LILA-SSA intrinsics.  The physical LILA-SSA value is always
//! f32; the semantic types below say whether that value is a number (`F`), an
//! object handle (`H`), a string id (`S`) or no value (`V`).  f64 is never a
//! host argument or return type.
//!
//! Existing typed `dom_*` WebGL intrinsics keep their original runtime paths.
//! New `host_*` intrinsics lower through DOM_JS selector 65 numeric op codes:
//! math/performance reuse the existing runtime ops 39/40/41, and the rest use
//! the typed host op window 64..255.  No old pipeline path is changed.

use std::sync::OnceLock;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HT {
    /// f32 number (or boolean encoded as f32)
    F,
    /// object / DOM / GL / audio handle (f32 tagged value)
    H,
    /// string id (f32 FNV-1a id; no implicit f64)
    S,
    /// no return value
    V,
}

impl HT {
    pub fn text(self) -> &'static str {
        match self {
            HT::F => "f32",
            HT::H => "handle",
            HT::S => "str",
            HT::V => "void",
        }
    }
}

#[derive(Clone, Debug)]
pub struct HostSig {
    pub name: &'static str,
    pub params: Vec<HT>,
    pub ret: HT,
    /// 0 = existing typed `dom_*` intrinsic; otherwise DOM_JS selector-65 op.
    pub op: u16,
    /// Math op kind for op 39, otherwise 0.
    pub sub: u16,
}

impl HostSig {
    pub fn sig_text(&self) -> String {
        let ps: Vec<&str> = self.params.iter().map(|t| t.text()).collect();
        format!("({}) -> {}", ps.join(", "), self.ret.text())
    }
}

fn build() -> Vec<HostSig> {
    let f = HT::F;
    let h = HT::H;
    let s = HT::S;
    let v = HT::V;
    let mut out: Vec<HostSig> = Vec::new();
    let mut next_op: u16 = 64;
    macro_rules! add {
        ($name:expr, $params:expr, $ret:expr) => {{
            let op = next_op;
            next_op += 1;
            out.push(HostSig { name: $name, params: $params.to_vec(), ret: $ret, op, sub: 0 });
        }};
    }
    macro_rules! special {
        ($name:expr, $params:expr, $ret:expr, $op:expr, $sub:expr) => {{
            out.push(HostSig { name: $name, params: $params.to_vec(), ret: $ret, op: $op, sub: $sub });
        }};
    }
    macro_rules! existing {
        ($out:expr, $name:expr, $params:expr, $ret:expr) => {{
            $out.push(HostSig { name: $name, params: $params.to_vec(), ret: $ret, op: 0, sub: 0 });
        }};
    }

    // ---- existing typed WebGL intrinsics (runtime selectors 0..25) ----------
    // op=0 marks an existing dom_* intrinsic handled by the old typed path.
    existing!(out, "dom_create_shader", &[f], h);
    existing!(out, "dom_shader_source", &[h, s], v);
    existing!(out, "dom_compile_shader", &[h], v);
    existing!(out, "dom_create_program", &[], h);
    existing!(out, "dom_attach_shader", &[h, h], v);
    existing!(out, "dom_link_program", &[h], v);
    existing!(out, "dom_use_program", &[h], v);
    existing!(out, "dom_get_attrib_location", &[h, s], h);
    existing!(out, "dom_get_uniform_location", &[h, s], h);
    existing!(out, "dom_enable_vertex_attrib_array", &[f], v);
    existing!(out, "dom_vertex_attrib_pointer", &[f, f, f, f, f, f], v);
    existing!(out, "dom_uniform1f", &[h, f], v);
    existing!(out, "dom_uniform3f", &[h, f, f, f], v);
    existing!(out, "dom_clear_color", &[f, f, f, f], v);
    existing!(out, "dom_clear", &[f], v);
    existing!(out, "dom_viewport", &[f, f, f, f], v);
    existing!(out, "dom_draw_elements", &[f, f, f, f], v);
    existing!(out, "dom_create_buffer", &[], h);
    existing!(out, "dom_bind_buffer", &[f, h], v);

    // ---- WebGL methods not covered by the existing typed dom_* set -------
    add!("host_gl_get_shader_parameter", &[h, f], f);
    add!("host_gl_get_shader_info_log", &[h], s);
    add!("host_gl_get_program_parameter", &[h, f], f);
    add!("host_gl_get_program_info_log", &[h], s);
    add!("host_gl_enable", &[f], v);
    add!("host_gl_uniform2f", &[h, f, f], v);
    add!("host_gl_uniform3fv", &[h, h], v);
    add!("host_gl_uniform4fv", &[h, h], v);
    add!("host_gl_uniform_matrix4fv", &[h, f, h], v);
    add!("host_gl_buffer_data", &[f, h, f], v);
    // WebGL enum constants
    add!("host_gl_enum_compile_status", &[], f);
    add!("host_gl_enum_link_status", &[], f);
    add!("host_gl_enum_vertex_shader", &[], f);
    add!("host_gl_enum_fragment_shader", &[], f);
    add!("host_gl_enum_array_buffer", &[], f);
    add!("host_gl_enum_element_array_buffer", &[], f);
    add!("host_gl_enum_static_draw", &[], f);
    add!("host_gl_enum_float", &[], f);
    add!("host_gl_enum_unsigned_short", &[], f);
    add!("host_gl_enum_triangles", &[], f);
    add!("host_gl_enum_color_buffer_bit", &[], f);
    add!("host_gl_enum_depth_buffer_bit", &[], f);
    add!("host_gl_enum_depth_test", &[], f);
    add!("host_gl_enum_cull_face", &[], f);

    // ---- document / window / storage / performance / canvas / timers -----
    add!("host_document_get_element_by_id", &[s], h);
    add!("host_document_create_element", &[s], h);
    add!("host_document_query_all", &[s], h);
    add!("host_document_add_event_listener", &[s, h], v);
    add!("host_document_body", &[], h);
    add!("host_document_hidden", &[], f);
    add!("host_document_exec_command", &[s], f);
    add!("host_window_audio_context", &[], h);
    add!("host_window_webkit_audio_context", &[], h);
    add!("host_window_add_event_listener", &[s, h], v);
    add!("host_storage_get_item", &[s], s);
    add!("host_storage_set_item", &[s, s], v);
    add!("host_storage_remove_item", &[s], v);
    special!("host_performance_now", &[], f, 41, 0);
    add!("host_canvas_get_context", &[h, s, h], h);
    add!("host_canvas_get_width", &[h], f);
    add!("host_canvas_set_width", &[h, f], v);
    add!("host_canvas_get_height", &[h], f);
    add!("host_canvas_set_height", &[h, f], v);
    add!("host_request_animation_frame", &[h], h);
    add!("host_set_timeout", &[h, f], h);

    // ---- DOM element surface ---------------------------------------------
    add!("host_dom_add_event_listener", &[h, s, h], v);
    add!("host_dom_append_child", &[h, h], h);
    add!("host_dom_append", &[h, h, h, h], h);
    add!("host_dom_remove", &[h], v);
    add!("host_dom_click", &[h], v);
    add!("host_dom_focus", &[h], v);
    add!("host_dom_select", &[h], v);
    add!("host_dom_class_list_get", &[h], h);
    add!("host_dom_class_list_add", &[h, s], v);
    add!("host_dom_class_list_remove", &[h, s], v);
    add!("host_dom_class_list_toggle", &[h, s, f], v);
    add!("host_dom_class_list_contains", &[h, s], f);
    add!("host_dom_style_get", &[h], h);
    add!("host_dom_style_set_property", &[h, s, s], v);
    add!("host_dom_set_text_content", &[h, s], v);
    add!("host_dom_get_text_content", &[h], s);
    add!("host_dom_set_inner_html", &[h, s], v);
    add!("host_dom_get_inner_html", &[h], s);
    add!("host_dom_get_value", &[h], s);
    add!("host_dom_set_value", &[h, s], v);
    add!("host_dom_get_width", &[h], f);
    add!("host_dom_set_width", &[h, f], v);
    add!("host_dom_get_height", &[h], f);
    add!("host_dom_set_height", &[h, f], v);
    add!("host_dom_get_hidden", &[h], f);
    add!("host_dom_set_hidden", &[h, f], v);
    add!("host_dom_get_children", &[h], h);
    add!("host_dom_get_attribute", &[h, s], s);
    add!("host_dom_set_attribute", &[h, s, s], v);
    add!("host_dom_set_href", &[h, s], v);
    add!("host_dom_set_download", &[h, s], v);
    add!("host_dom_get_files", &[h], h);
    add!("host_dom_set_class_name", &[h, s], v);
    add!("host_dom_set_title", &[h, s], v);
    add!("host_dom_set_type", &[h, s], v);
    add!("host_dom_set_placeholder", &[h, s], v);
    add!("host_dom_closest", &[h, s], h);

    // ---- event objects ----------------------------------------------------
    add!("host_event_get_pointer_id", &[h], f);
    add!("host_event_get_client_x", &[h], f);
    add!("host_event_get_client_y", &[h], f);
    add!("host_event_get_delta_y", &[h], f);
    add!("host_event_get_key", &[h], s);
    add!("host_event_get_code", &[h], s);
    add!("host_event_get_button", &[h], f);
    add!("host_event_get_pointer_type", &[h], s);
    add!("host_event_get_type", &[h], s);
    add!("host_event_get_target", &[h], h);
    add!("host_event_get_data_transfer", &[h], h);
    add!("host_event_prevent_default", &[h], v);
    add!("host_event_stop_propagation", &[h], v);

    // ---- WebAudio ---------------------------------------------------------
    add!("host_audio_context_create", &[], h);
    add!("host_audio_create_gain", &[h], h);
    add!("host_audio_create_oscillator", &[h], h);
    add!("host_audio_create_biquad_filter", &[h], h);
    add!("host_audio_create_buffer", &[h, f, f, f], h);
    add!("host_audio_create_buffer_source", &[h], h);
    add!("host_audio_resume", &[h], v);
    add!("host_audio_get_current_time", &[h], f);
    add!("host_audio_get_destination", &[h], h);
    add!("host_audio_get_sample_rate", &[h], f);
    add!("host_audio_get_state", &[h], s);
    add!("host_audio_node_get_type", &[h], s);
    add!("host_audio_node_set_type", &[h, s], v);
    add!("host_audio_node_get_buffer", &[h], h);
    add!("host_audio_node_set_buffer", &[h, h], v);
    add!("host_audio_node_connect", &[h, h], v);
    add!("host_audio_node_start", &[h, f], v);
    add!("host_audio_node_stop", &[h, f], v);
    add!("host_audio_node_get_frequency", &[h], h);
    add!("host_audio_node_get_gain", &[h], h);
    add!("host_audio_param_get_value", &[h], f);
    add!("host_audio_param_set_value", &[h, f], v);
    add!("host_audio_param_set_value_at_time", &[h, f, f], v);
    add!("host_audio_param_exponential_ramp", &[h, f, f], v);
    add!("host_audio_param_linear_ramp", &[h, f, f], v);
    add!("host_audio_param_set_target", &[h, f, f, f], v);
    add!("host_audio_buffer_get_channel_data", &[h, f], h);

    // ---- files / blob / URL / clipboard / console ------------------------
    add!("host_filereader_create", &[], h);
    add!("host_filereader_set_onload", &[h, h], v);
    add!("host_filereader_read_as_text", &[h, h], v);
    add!("host_filereader_get_result", &[h], s);
    add!("host_file_get_name", &[h], s);
    add!("host_blob_create", &[h, h], h);
    add!("host_url_create_object_url", &[h], s);
    add!("host_clipboard_write_text", &[s], h);
    add!("host_console_error", &[s], v);

    // ---- Math (typed f32 intrinsics; no implicit f64) ---------------------
    special!("host_math_abs", &[f], f, 39, 0);
    special!("host_math_floor", &[f], f, 39, 1);
    special!("host_math_ceil", &[f], f, 39, 2);
    special!("host_math_round", &[f], f, 39, 3);
    special!("host_math_min", &[f, f], f, 39, 4);
    special!("host_math_max", &[f, f], f, 39, 5);
    special!("host_math_sin", &[f], f, 39, 6);
    special!("host_math_cos", &[f], f, 39, 7);
    special!("host_math_tan", &[f], f, 39, 8);
    special!("host_math_exp", &[f], f, 39, 11);
    special!("host_math_pow", &[f, f], f, 39, 13);
    special!("host_math_atan2", &[f, f], f, 39, 14);
    special!("host_math_sign", &[f], f, 39, 15);
    special!("host_math_random_ref", &[], h, 40, 0);
    add!("host_math_hypot3", &[f, f, f], f);
    add!("host_math_pi", &[], f);
    add!("host_math_sqrt1_2", &[], f);
    out
}

pub fn all() -> &'static [HostSig] {
    static ALL: OnceLock<Vec<HostSig>> = OnceLock::new();
    ALL.get_or_init(build).as_slice()
}

pub fn lookup(name: &str) -> Option<&'static HostSig> {
    all().iter().find(|s| s.name == name)
}
