#!/usr/bin/env node
// Slice A12.3 independent AST inventory for the Turbo Rush page script.
// Counts every host touch directly from Acorn's AST (no lowering metadata) and
// compares it with the resolved host-surface JSON emitted by `lilac js-host`.
//
// Usage: node --expose-internals scripts/js_host_inventory.mjs \
//          --script SCRIPT.js --host-json HOST.json
import fs from 'node:fs';
import { createRequire } from 'node:module';
const require = createRequire(import.meta.url);
const acorn = require('internal/deps/acorn/acorn/dist/acorn');

const argv = process.argv.slice(2);
function flag(name) {
  const i = argv.indexOf(name);
  if (i < 0 || i + 1 >= argv.length) {
    console.error(`usage: js_host_inventory.mjs --script FILE --host-json FILE`);
    process.exit(2);
  }
  return argv[i + 1];
}
const scriptPath = flag('--script');
const hostPath = flag('--host-json');
const src = fs.readFileSync(scriptPath, 'utf8');
const ast = acorn.parse(src, { ecmaVersion: 2022, sourceType: 'script', allowAwaitOutsideFunction: true, locations: true });

const members = [];
const calls = [];
const news = [];
function identName(n) {
  if (!n) return null;
  if (n.type === 'Identifier') return n.name;
  return null;
}
function walk(n, parent) {
  if (!n || typeof n !== 'object') return;
  if (Array.isArray(n)) { for (const x of n) walk(x, parent); return; }
  if (n.type === 'MemberExpression' && !n.computed && n.property.type === 'Identifier') {
    const prop = n.property.name;
    const assignLeft = parent && parent.type === 'AssignmentExpression' && parent.left === n;
    members.push({
      prop,
      line: n.loc.start.line,
      objName: identName(n.object),
      objProp: n.object && n.object.type === 'MemberExpression' && !n.object.computed && n.object.property.type === 'Identifier' ? n.object.property.name : null,
      assignLeft,
      callCallee: parent && parent.type === 'CallExpression' && parent.callee === n,
    });
  }
  if (n.type === 'CallExpression') {
    const callee = n.callee;
    if (callee.type === 'MemberExpression' && !callee.computed && callee.property.type === 'Identifier') {
      calls.push({
        prop: callee.property.name,
        line: n.loc.start.line,
        objName: identName(callee.object),
        objRoot: callee.object && callee.object.type === 'Identifier' ? callee.object.name : null,
        objProp: callee.object && callee.object.type === 'MemberExpression' && !callee.object.computed && callee.object.property.type === 'Identifier' ? callee.object.property.name : null,
        argc: n.arguments.length,
      });
    } else if (callee.type === 'Identifier') {
      calls.push({ prop: null, ident: callee.name, line: n.loc.start.line, argc: n.arguments.length });
    }
  }
  if (n.type === 'NewExpression') {
    news.push({ ident: identName(n.callee), line: n.loc.start.line });
  }
  for (const k in n) {
    if (k === 'loc' || k === 'start' || k === 'end') continue;
    const v = n[k];
    if (Array.isArray(v)) { for (const x of v) walk(x, n); }
    else if (v && typeof v === 'object' && v.type) walk(v, n);
  }
}
walk(ast, null);

const cnt = (arr, pred) => arr.filter(pred).length;
const mc = (prop, pred = () => true) => cnt(members, m => m.prop === prop && pred(m));
const cc = (prop, pred = () => true) => cnt(calls, c => c.prop === prop && pred(c));
const expected = {};
const add = (name, n) => { expected[name] = (expected[name] || 0) + n; };

// ---- prompt inventory categories (independent AST counts) -----------------
const docMembers = members.filter(m => m.objName === 'document');
const docCalls = calls.filter(c => c.objRoot === 'document');
const windowMembers = members.filter(m => m.objName === 'window');
const storageCalls = calls.filter(c => c.objRoot === 'localStorage');
const mathMembers = members.filter(m => m.objName === 'Math');
const glMembers = members.filter(m => (m.objName === 'gl' || m.objName === 'glCtx'));
const glCalls = calls.filter(c => c.objRoot === 'gl' || c.objRoot === 'glCtx');
const glEnums = glMembers.filter(m => /^[A-Z0-9_]+$/.test(m.prop));

const inv = {
  document: docMembers.length,
  document_calls: docCalls.length,
  window: windowMembers.length,
  local_storage: storageCalls.length,
  performance_now: cc('now', c => c.objRoot === 'performance'),
  math: mathMembers.length,
  gl_method_calls: glCalls.length,
  gl_enum_reads: glEnums.length,
  canvas_get_context: cc('getContext', c => c.objRoot === 'canvas'),
  request_animation_frame: calls.filter(c => c.ident === 'requestAnimationFrame').length,
  set_timeout: calls.filter(c => c.ident === 'setTimeout').length,
  add_event_listener_global: calls.filter(c => c.ident === 'addEventListener').length,
  add_event_listener_member: cc('addEventListener', c => c.objRoot !== undefined),
  add_event_listener_document: cc('addEventListener', c => c.objRoot === 'document'),
  prevent_default: cc('preventDefault'),
  stop_propagation: cc('stopPropagation'),
};

// ---- document / window / storage ------------------------------------------
add('host_document_get_element_by_id', cc('getElementById', c => c.objRoot === 'document'));
add('host_document_create_element', cc('createElement', c => c.objRoot === 'document'));
add('host_document_query_all', cc('querySelectorAll', c => c.objRoot === 'document'));
add('host_document_add_event_listener', cc('addEventListener', c => c.objRoot === 'document'));
add('host_document_body', docMembers.filter(m => m.prop === 'body').length);
add('host_document_hidden', docMembers.filter(m => m.prop === 'hidden').length);
add('host_document_exec_command', cc('execCommand', c => c.objRoot === 'document'));
add('host_window_audio_context', windowMembers.filter(m => m.prop === 'AudioContext').length);
add('host_window_webkit_audio_context', windowMembers.filter(m => m.prop === 'webkitAudioContext').length);
add('host_window_add_event_listener', calls.filter(c => c.ident === 'addEventListener').length);
add('host_storage_get_item', storageCalls.filter(c => c.prop === 'getItem').length);
add('host_storage_set_item', storageCalls.filter(c => c.prop === 'setItem').length);
add('host_storage_remove_item', storageCalls.filter(c => c.prop === 'removeItem').length);
add('host_performance_now', inv.performance_now);

// ---- Math -----------------------------------------------------------------
const mathMap = {
  abs: 'host_math_abs', floor: 'host_math_floor', ceil: 'host_math_ceil',
  round: 'host_math_round', min: 'host_math_min', max: 'host_math_max',
  sin: 'host_math_sin', cos: 'host_math_cos', tan: 'host_math_tan',
  exp: 'host_math_exp', pow: 'host_math_pow', atan2: 'host_math_atan2',
  sign: 'host_math_sign', hypot: 'host_math_hypot3', random: 'host_math_random_ref',
  PI: 'host_math_pi', SQRT1_2: 'host_math_sqrt1_2',
};
for (const m of mathMembers) {
  if (mathMap[m.prop]) add(mathMap[m.prop], 1);
}

// ---- canvas / timers ------------------------------------------------------
add('host_canvas_get_context', inv.canvas_get_context);
add('host_request_animation_frame', inv.request_animation_frame);
add('host_set_timeout', inv.set_timeout);

// ---- WebGL -----------------------------------------------------------------
const glMethodMap = {
  getShaderParameter: 'host_gl_get_shader_parameter',
  getShaderInfoLog: 'host_gl_get_shader_info_log',
  getProgramParameter: 'host_gl_get_program_parameter',
  getProgramInfoLog: 'host_gl_get_program_info_log',
  enable: 'host_gl_enable',
  uniform2f: 'host_gl_uniform2f',
  uniform3fv: 'host_gl_uniform3fv',
  uniform4fv: 'host_gl_uniform4fv',
  uniformMatrix4fv: 'host_gl_uniform_matrix4fv',
  bufferData: 'host_gl_buffer_data',
  createShader: 'dom_create_shader', shaderSource: 'dom_shader_source',
  compileShader: 'dom_compile_shader', createProgram: 'dom_create_program',
  attachShader: 'dom_attach_shader', linkProgram: 'dom_link_program',
  useProgram: 'dom_use_program', getAttribLocation: 'dom_get_attrib_location',
  getUniformLocation: 'dom_get_uniform_location',
  enableVertexAttribArray: 'dom_enable_vertex_attrib_array',
  vertexAttribPointer: 'dom_vertex_attrib_pointer',
  uniform1f: 'dom_uniform1f', uniform3f: 'dom_uniform3f',
  clearColor: 'dom_clear_color', clear: 'dom_clear', viewport: 'dom_viewport',
  drawElements: 'dom_draw_elements', createBuffer: 'dom_create_buffer',
  bindBuffer: 'dom_bind_buffer',
};
for (const c of glCalls) {
  if (glMethodMap[c.prop]) add(glMethodMap[c.prop], 1);
}
const glEnumMap = {
  COMPILE_STATUS: 'host_gl_enum_compile_status', LINK_STATUS: 'host_gl_enum_link_status',
  VERTEX_SHADER: 'host_gl_enum_vertex_shader', FRAGMENT_SHADER: 'host_gl_enum_fragment_shader',
  ARRAY_BUFFER: 'host_gl_enum_array_buffer', ELEMENT_ARRAY_BUFFER: 'host_gl_enum_element_array_buffer',
  STATIC_DRAW: 'host_gl_enum_static_draw', FLOAT: 'host_gl_enum_float',
  UNSIGNED_SHORT: 'host_gl_enum_unsigned_short', TRIANGLES: 'host_gl_enum_triangles',
  COLOR_BUFFER_BIT: 'host_gl_enum_color_buffer_bit', DEPTH_BUFFER_BIT: 'host_gl_enum_depth_buffer_bit',
  DEPTH_TEST: 'host_gl_enum_depth_test', CULL_FACE: 'host_gl_enum_cull_face',
};
for (const m of glEnums) {
  if (glEnumMap[m.prop]) add(glEnumMap[m.prop], 1);
}

// ---- DOM methods / properties ---------------------------------------------
add('host_dom_add_event_listener', cc('addEventListener', c => c.objRoot !== undefined && c.objRoot !== 'document'));
add('host_dom_append_child', cc('appendChild'));
add('host_dom_append', cc('append'));
add('host_dom_remove', cc('remove', c => c.argc === 0));
add('host_dom_click', cc('click', c => c.objName !== 'sfx'));
add('host_dom_focus', cc('focus'));
add('host_dom_select', cc('select'));
add('host_dom_closest', cc('closest'));
add('host_dom_class_list_get', mc('classList'));
add('host_dom_class_list_add', cc('add', c => c.objProp === 'classList'));
add('host_dom_class_list_remove', cc('remove', c => c.objProp === 'classList'));
add('host_dom_class_list_toggle', cc('toggle', c => c.objProp === 'classList'));
add('host_dom_class_list_contains', cc('contains', c => c.objProp === 'classList'));
add('host_dom_style_get', mc('style'));
add('host_dom_style_set_property', mc('style'));
const valKind = m => (m.objProp === 'gain' || m.objProp === 'frequency') ? 'audio' : 'dom';
add('host_dom_set_text_content', mc('textContent', m => m.assignLeft));
add('host_dom_get_text_content', mc('textContent', m => !m.assignLeft));
add('host_dom_set_inner_html', mc('innerHTML', m => m.assignLeft));
add('host_dom_get_inner_html', mc('innerHTML', m => !m.assignLeft));
add('host_dom_get_value', mc('value', m => valKind(m) === 'dom' && !m.assignLeft));
add('host_dom_set_value', mc('value', m => valKind(m) === 'dom' && m.assignLeft));
add('host_dom_get_width', 0);
add('host_dom_set_width', 0);
add('host_dom_get_height', 0);
add('host_dom_set_height', 0);
add('host_canvas_get_width', mc('width', m => m.objName === 'canvas' && !m.assignLeft));
add('host_canvas_set_width', mc('width', m => m.objName === 'canvas' && m.assignLeft));
add('host_canvas_get_height', mc('height', m => m.objName === 'canvas' && !m.assignLeft));
add('host_canvas_set_height', mc('height', m => m.objName === 'canvas' && m.assignLeft));
add('host_dom_get_hidden', 0);
add('host_dom_set_hidden', 0);
add('host_dom_get_children', mc('children'));
add('host_dom_get_files', mc('files'));
add('host_dom_set_class_name', mc('className', m => m.assignLeft));
add('host_dom_set_title', mc('title', m => m.assignLeft));
add('host_dom_set_placeholder', mc('placeholder', m => m.assignLeft));
add('host_dom_set_href', mc('href', m => m.assignLeft));
add('host_dom_set_download', mc('download', m => m.assignLeft));
const audioTypeNames = new Set(['eng1', 'eng2', 'eng3', 'engF', 'o', 'f', 'osc', 'lpf']);
const domTypeNames = new Set(['t', 'b']);
add('host_audio_node_set_type', mc('type', m => m.assignLeft && audioTypeNames.has(m.objName)));
add('host_dom_set_type', mc('type', m => m.assignLeft && domTypeNames.has(m.objName)));

// ---- event objects --------------------------------------------------------
add('host_event_prevent_default', inv.prevent_default);
add('host_event_stop_propagation', inv.stop_propagation);
add('host_event_get_pointer_id', mc('pointerId'));
add('host_event_get_client_x', mc('clientX'));
add('host_event_get_client_y', mc('clientY'));
add('host_event_get_delta_y', mc('deltaY'));
add('host_event_get_key', mc('key'));
add('host_event_get_code', mc('code'));
add('host_event_get_button', mc('button'));
add('host_event_get_pointer_type', mc('pointerType'));
add('host_event_get_type', 0);
add('host_event_get_target', mc('target'));
add('host_event_get_data_transfer', mc('dataTransfer'));

// ---- WebAudio / files / URL / clipboard / console -------------------------
add('host_audio_context_create', cnt(news, n => n.ident === 'Ctor' || n.ident === 'AudioContext' || n.ident === 'webkitAudioContext'));
add('host_audio_create_gain', cc('createGain'));
add('host_audio_create_oscillator', cc('createOscillator'));
add('host_audio_create_biquad_filter', cc('createBiquadFilter'));
add('host_audio_create_buffer', cc('createBuffer', c => c.objRoot === 'AC'));
add('host_audio_create_buffer_source', cc('createBufferSource'));
add('host_audio_resume', cc('resume'));
add('host_audio_get_current_time', mc('currentTime'));
add('host_audio_get_destination', mc('destination'));
add('host_audio_get_sample_rate', mc('sampleRate'));
add('host_audio_get_state', mc('state'));
add('host_audio_node_get_type', 0);
add('host_audio_node_get_buffer', 0);
add('host_audio_node_set_buffer', mc('buffer', m => m.assignLeft));
add('host_audio_node_connect', cc('connect'));
add('host_audio_node_start', cc('start'));
add('host_audio_node_stop', cc('stop'));
add('host_audio_node_get_frequency', mc('frequency'));
add('host_audio_node_get_gain', mc('gain'));
add('host_audio_param_get_value', 0);
add('host_audio_param_set_value', mc('value', m => valKind(m) === 'audio' && m.assignLeft));
add('host_audio_param_set_value_at_time', cc('setValueAtTime'));
add('host_audio_param_exponential_ramp', cc('exponentialRampToValueAtTime'));
add('host_audio_param_linear_ramp', cc('linearRampToValueAtTime'));
add('host_audio_param_set_target', cc('setTargetAtTime'));
add('host_audio_buffer_get_channel_data', cc('getChannelData'));
add('host_filereader_create', cnt(news, n => n.ident === 'FileReader'));
add('host_filereader_set_onload', mc('onload', m => m.assignLeft));
add('host_filereader_read_as_text', cc('readAsText'));
add('host_filereader_get_result', mc('result', m => !m.assignLeft));
add('host_file_get_name', mc('name'));
add('host_blob_create', cnt(news, n => n.ident === 'Blob'));
add('host_url_create_object_url', cc('createObjectURL'));
add('host_clipboard_write_text', cc('writeText'));
add('host_console_error', cc('error', c => c.objRoot === 'console'));

// ---- compare against lilac js-host JSON -----------------------------------
const host = JSON.parse(fs.readFileSync(hostPath, 'utf8'));
let pass = 0, fail = 0;
const ok = (cond, good, bad) => {
  if (cond) { console.log(`PASS: ${good}`); pass++; }
  else { console.log(`FAIL: ${bad}`); fail++; }
};
const counts = host.counts || {};
const sigs = host.signatures || {};
ok(host.unresolved === 0, 'host JSON unresolved=0', `host JSON unresolved=${host.unresolved}`);
ok(host.untyped === 0, 'host JSON untyped=0', `host JSON untyped=${host.untyped}`);
const siteSum = Object.values(counts).reduce((a, b) => a + b, 0);
ok(host.total_call_sites === siteSum, `host call sites total=${siteSum}`, `total_call_sites=${host.total_call_sites} != count sum ${siteSum}`);
ok(host.distinct_intrinsics === Object.keys(counts).length, `distinct intrinsics=${host.distinct_intrinsics}`, 'distinct count mismatch');
ok(Object.values(sigs).every(s => !String(s).includes('f64')), 'no f64 in any host signature', 'f64 signature found');
ok(Object.keys(counts).every(k => typeof sigs[k] === 'string' && sigs[k].includes('->')), 'every host intrinsic has a fixed signature', 'missing signature');

// Prompt inventory assertions (independent AST counts).
ok(inv.document === 26, 'inventory: document refs = 26', `inventory document=${inv.document}`);
ok(inv.window === 2, 'inventory: window refs = 2', `inventory window=${inv.window}`);
ok(inv.local_storage === 17, 'inventory: localStorage refs = 17', `inventory localStorage=${inv.local_storage}`);
ok(inv.performance_now === 1, 'inventory: performance.now = 1', `inventory performance.now=${inv.performance_now}`);
ok(inv.math === 147, 'inventory: Math refs = 147', `inventory Math=${inv.math}`);
ok(inv.gl_method_calls === 73, 'inventory: gl method calls = 73 (measured)', `inventory gl method calls=${inv.gl_method_calls}`);
ok(inv.gl_enum_reads === 20, 'inventory: gl enum reads = 20', `inventory gl enum reads=${inv.gl_enum_reads}`);
ok(inv.request_animation_frame === 2, 'inventory: requestAnimationFrame = 2', `inventory rAF=${inv.request_animation_frame}`);
ok(inv.set_timeout === 6, 'inventory: setTimeout = 6', `inventory setTimeout=${inv.set_timeout}`);
ok(inv.add_event_listener_global + inv.add_event_listener_member === 43, 'inventory: addEventListener total = 43', `inventory addEventListener=${inv.add_event_listener_global + inv.add_event_listener_member}`);

// Every expected intrinsic must match the resolved table count exactly, and
// the resolved table must contain no intrinsic absent from the inventory.
let mismatches = 0;
for (const [name, n] of Object.entries(expected)) {
  if (n === 0 && !(name in counts)) continue;
  if ((counts[name] || 0) !== n) {
    console.log(`FAIL: host count mismatch '${name}': table=${counts[name] || 0} inventory=${n}`);
    mismatches++; fail++;
  }
}
for (const name of Object.keys(counts)) {
  if (!(name in expected)) {
    console.log(`FAIL: host intrinsic '${name}' is absent from the AST inventory`);
    mismatches++; fail++;
  }
}
if (mismatches === 0) {
  console.log(`PASS: host table counts match AST inventory for ${Object.keys(expected).filter(k => expected[k] > 0).length} intrinsics`);
  pass++;
}
console.log(`SUMMARY: ${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
