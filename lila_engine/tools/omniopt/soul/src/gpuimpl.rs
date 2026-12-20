//! v2.35 — the wgpu dispatch layer (feature "gpu"): ONE device, ONE
//! pipeline, reusable buffers; the batch pack→dispatch→readback path.
//! Native: vulkan (lavapipe in this sandbox), sync via pollster.
//! Wasm: the WebGPU backend — new_async()/dispatch_async() are the
//! await points the Plane's re-run protocol owns (see gpuoracle.rs).
//! The pipeline/buffer setup is ONE shared builder so both targets
//! build byte-identical GPU state.

#![allow(clippy::all)]

use crate::gpuoracle::{GpuCand, Matrix, WGSL_ORACLE, BATCH_CANDS, GPU_PROG};
use crate::oracle::{tuple_set, TUPLE_COUNT};
use wgpu::util::DeviceExt;

pub struct GpuDevice {
    pub(crate) device: wgpu::Device,
    pub(crate) queue: wgpu::Queue,
    pub(crate) pipeline: wgpu::ComputePipeline,
    #[allow(dead_code)]
    pub(crate) layout: wgpu::BindGroupLayout,
    /// the FIXED tuple set, uploaded once
    #[allow(dead_code)]
    pub(crate) b_tuples: wgpu::Buffer,
    pub(crate) b_progs: wgpu::Buffer,
    pub(crate) b_meta: wgpu::Buffer,
    pub(crate) b_out: wgpu::Buffer,
    pub(crate) b_download: wgpu::Buffer,
    pub(crate) bind_full: wgpu::BindGroup,
    pub(crate) adapter_info: String,
}

/// the shared pipeline + buffer setup — native new() and wasm
/// new_async() both end here, so the GPU state (shader, layouts,
/// max-batch buffers, tuple upload) is identical on every target.
fn build_pipeline(device: &wgpu::Device, queue: &wgpu::Queue, adapter_info: &str) -> Option<GpuDevice> {
    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("soul-oracle-wgsl"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(WGSL_ORACLE)),
    });

    let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("soul-oracle-layout"),
        entries: &[
            bgl_entry(0),
            bgl_entry(1),
            bgl_entry(2),
            bgl_entry_readwrite(3),
        ],
    });

    let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some("soul-oracle-pipeline-layout"),
        bind_group_layouts: &[Some(&layout)],
        immediate_size: 0,
    });

    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: Some("soul-oracle-pipeline"),
        layout: Some(&pipeline_layout),
        module: &module,
        entry_point: Some("main"),
        compilation_options: wgpu::PipelineCompilationOptions::default(),
        cache: None,
    });

    // the fixed tuple set — 64 tuples × 6 args × (lo,hi) packed as
    // vec4 = (arg_j.lo, arg_j.hi, arg_{j+1}.lo, arg_{j+1}.hi)
    let set = tuple_set();
    let mut twords: Vec<u32> = Vec::with_capacity(TUPLE_COUNT * 12);
    for t in set.iter() {
        for pair in t.chunks(2) {
            twords.push(pair[0] as u32);
            twords.push((pair[0] >> 32) as u32);
            if pair.len() > 1 {
                twords.push(pair[1] as u32);
                twords.push((pair[1] >> 32) as u32);
            } else {
                twords.push(0);
                twords.push(0);
            }
        }
    }

    let b_tuples = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("tuples"),
        contents: bytemuck_u32(&twords),
        usage: wgpu::BufferUsages::STORAGE,
    });
    let b_progs = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("progs"),
        size: (BATCH_CANDS * GPU_PROG * 16) as u64,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let b_meta = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("meta"),
        size: (BATCH_CANDS * 16) as u64,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let b_out = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("out"),
        size: (BATCH_CANDS * TUPLE_COUNT * 16) as u64,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
        mapped_at_creation: false,
    });
    let b_download = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("download"),
        size: (BATCH_CANDS * TUPLE_COUNT * 16) as u64,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    let bind_full = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("soul-oracle-bind"),
        layout: &layout,
        entries: &[
            wgpu::BindGroupEntry { binding: 0, resource: b_tuples.as_entire_binding() },
            wgpu::BindGroupEntry { binding: 1, resource: b_progs.as_entire_binding() },
            wgpu::BindGroupEntry { binding: 2, resource: b_meta.as_entire_binding() },
            wgpu::BindGroupEntry { binding: 3, resource: b_out.as_entire_binding() },
        ],
    });

    Some(GpuDevice {
        device: device.clone(),
        queue: queue.clone(),
        pipeline,
        layout,
        b_tuples,
        b_progs,
        b_meta,
        b_out,
        b_download,
        bind_full,
        adapter_info: adapter_info.to_string(),
    })
}

fn bgl_entry(binding: u32) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility: wgpu::ShaderStages::COMPUTE,
        ty: wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Storage { read_only: true },
            min_binding_size: None,
            has_dynamic_offset: false,
        },
        count: None,
    }
}

fn bgl_entry_readwrite(binding: u32) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility: wgpu::ShaderStages::COMPUTE,
        ty: wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Storage { read_only: false },
            min_binding_size: None,
            has_dynamic_offset: false,
        },
        count: None,
    }
}

/// pack a batch into the (progs, meta) u32 words — the WGSL buffer
/// layout: progs = per candidate GPU_PROG × vec4 (op, pad, imm_lo,
/// imm_hi); meta = per candidate vec3<u32> at 16-byte stride (w,
/// max_stack, n_instr, pad)
fn pack_batch(cands: &[GpuCand]) -> (Vec<u32>, Vec<u32>) {
    let mut pwords: Vec<u32> = vec![0; BATCH_CANDS * GPU_PROG * 4];
    let mut mwords: Vec<u32> = vec![0; BATCH_CANDS * 4];
    for (ci, c) in cands.iter().enumerate() {
        mwords[ci * 4] = c.w;
        mwords[ci * 4 + 1] = c.max_stack;
        mwords[ci * 4 + 2] = c.code.len() as u32;
        for (k, &(op, imm)) in c.code.iter().enumerate() {
            let at = (ci * GPU_PROG + k) * 4;
            pwords[at] = op;
            pwords[at + 2] = imm as u32;
            pwords[at + 3] = (imm >> 32) as u32;
        }
    }
    (pwords, mwords)
}

/// decode the readback words into the verdict matrix
fn decode_matrix(words: &[u32], n: usize) -> Matrix {
    let mut out: Matrix = Vec::with_capacity(n);
    for ci in 0..n {
        let mut row = Vec::with_capacity(TUPLE_COUNT);
        for t in 0..TUPLE_COUNT {
            let at = (ci * TUPLE_COUNT + t) * 4;
            if words[at + 2] != 0 {
                row.push(None);
            } else {
                row.push(Some((words[at] as u64) | ((words[at + 1] as u64) << 32)));
            }
        }
        out.push(row);
    }
    out
}

fn bytemuck_u32(words: &[u32]) -> &[u8] {
    // safe reinterpret (u32 → u8, native-endian LE on every target we ship)
    unsafe { std::slice::from_raw_parts(words.as_ptr() as *const u8, words.len() * 4) }
}

impl GpuDevice {
    /// probe adapter + device; None on any failure (the Plane falls
    /// back to CPU honestly). NATIVE (pollster). The wasm twin is
    /// new_async (the browser's navigator.gpu is promise-based).
    #[cfg(not(target_arch = "wasm32"))]
    pub fn new() -> Option<GpuDevice> {
        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor::new_without_display_handle());
        let adapter = match pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions::default())) {
            Ok(a) => a,
            Err(_) => return None,
        };
        let info = adapter.get_info();
        let adapter_info = format!("{} ({})", info.name, info.backend.to_str());
        let (device, queue) = match pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
            label: Some("soul-gpu-oracle"),
            required_features: wgpu::Features::empty(),
            required_limits: wgpu::Limits::downlevel_defaults(),
            ..Default::default()
        })) {
            Ok(dq) => dq,
            Err(_) => return None,
        };
        build_pipeline(&device, &queue, &adapter_info)
    }

    /// the adapter's name (the census reports who actually computed)
    pub fn adapter_name(&self) -> String {
        self.adapter_info.clone()
    }

    /// pack + dispatch + readback one batch. NATIVE: synchronous via
    /// pollster (the CLI / selftest / parity-hunt path).
    #[cfg(not(target_arch = "wasm32"))]
    pub fn dispatch(&self, cands: &[GpuCand]) -> Result<Matrix, String> {
        let n = cands.len().min(BATCH_CANDS);
        if cands.len() > BATCH_CANDS {
            return Err("batch too large".into());
        }
        let (pwords, mwords) = pack_batch(cands);
        self.queue.write_buffer(&self.b_progs, 0, bytemuck_u32(&pwords));
        self.queue.write_buffer(&self.b_meta, 0, bytemuck_u32(&mwords));

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("soul-oracle-enc") });
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("soul-oracle-pass"),
                timestamp_writes: None,
            });
            pass.set_pipeline(&self.pipeline);
            pass.set_bind_group(0, &self.bind_full, &[]);
            pass.dispatch_workgroups(n as u32, TUPLE_COUNT as u32, 1);
        }
        let bytes = (n * TUPLE_COUNT * 16) as u64;
        encoder.copy_buffer_to_buffer(&self.b_out, 0, &self.b_download, 0, bytes);
        self.queue.submit([encoder.finish()]);

        let slice = self.b_download.slice(..bytes);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        match self.device.poll(wgpu::PollType::wait_indefinitely()) {
            Ok(_) => {}
            Err(e) => return Err(format!("poll: {e:?}")),
        }
        let data = slice.get_mapped_range().map_err(|e| format!("map: {e:?}"))?;
        let words: Vec<u32> = data
            .chunks_exact(4)
            .map(|c| u32::from_ne_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        drop(data);
        self.b_download.unmap();
        Ok(decode_matrix(&words, n))
    }
}

/* ------------------------------------------------------------------ */
/* the wasm twins — async probe + dispatch (the WebGPU backend)        */
/* ------------------------------------------------------------------ */

#[cfg(target_arch = "wasm32")]
impl GpuDevice {
    /// async probe (native twin: new()). Identical setup via the
    /// shared build_pipeline; only the await points differ.
    pub async fn new_async() -> Option<GpuDevice> {
        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor::new_without_display_handle());
        let adapter = instance
            .request_adapter(&wgpu::RequestAdapterOptions::default())
            .await
            .ok()?;
        let info = adapter.get_info();
        let adapter_info = format!("{} ({})", info.name, info.backend.to_str());
        let (device, queue) = adapter
            .request_device(&wgpu::DeviceDescriptor {
                label: Some("soul-gpu-oracle"),
                required_features: wgpu::Features::empty(),
                required_limits: wgpu::Limits::downlevel_defaults(),
                ..Default::default()
            })
            .await
            .ok()?;
        build_pipeline(&device, &queue, &adapter_info)
    }

    /// alias for web.rs's async paths
    pub async fn new() -> Option<GpuDevice> {
        GpuDevice::new_async().await
    }

    /// async dispatch (native twin: dispatch()). Same packing; the
    /// readback's map_async resolves a JS promise the awaiter yields
    /// on — the browser's event loop turns, the callback fires, the
    /// await resumes (the await the re-run protocol exists to own).
    pub async fn dispatch_async(&self, cands: &[GpuCand]) -> Result<Matrix, String> {
        let n = cands.len().min(BATCH_CANDS);
        if cands.len() > BATCH_CANDS {
            return Err("batch too large".into());
        }
        let (pwords, mwords) = pack_batch(cands);
        self.queue.write_buffer(&self.b_progs, 0, bytemuck_u32(&pwords));
        self.queue.write_buffer(&self.b_meta, 0, bytemuck_u32(&mwords));

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("soul-oracle-enc") });
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("soul-oracle-pass"),
                timestamp_writes: None,
            });
            pass.set_pipeline(&self.pipeline);
            pass.set_bind_group(0, &self.bind_full, &[]);
            pass.dispatch_workgroups(n as u32, TUPLE_COUNT as u32, 1);
        }
        let bytes = (n * TUPLE_COUNT * 16) as u64;
        encoder.copy_buffer_to_buffer(&self.b_out, 0, &self.b_download, 0, bytes);
        self.queue.submit([encoder.finish()]);

        // map_async + await: the callback fires on a browser microtask
        // after this stack yields; the promise bridge lets us await it
        let slice = self.b_download.slice(..bytes);
        let (resolve, promise) = js_channel();
        slice.map_async(wgpu::MapMode::Read, move |r| {
            let _ = resolve.call1(&wasm_bindgen::JsValue::NULL, &wasm_bindgen::JsValue::from_bool(r.is_ok()));
        });
        let ok = wasm_bindgen_futures::JsFuture::from(promise)
            .await
            .map_err(|_| "map await failed".to_string())?
            .as_bool()
            .unwrap_or(false);
        if !ok {
            return Err("map failed".into());
        }
        let data = slice.get_mapped_range().map_err(|e| format!("map: {e:?}"))?;
        let words: Vec<u32> = data
            .chunks_exact(4)
            .map(|c| u32::from_ne_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        drop(data);
        self.b_download.unmap();
        Ok(decode_matrix(&words, n))
    }
}

/// a one-shot JS channel: (resolve, promise) — resolve(bool) settles
/// the promise the JsFuture awaits. The promise executor runs
/// synchronously in Promise::new, so the thread_local handoff is safe
/// on the wasm single thread.
#[cfg(target_arch = "wasm32")]
fn js_channel() -> (js_sys::Function, js_sys::Promise) {
    use std::cell::RefCell;
    thread_local! {
        static RESOLVE: RefCell<Option<js_sys::Function>> = const { RefCell::new(None) };
    }
    let promise = js_sys::Promise::new(&mut |resolve, _reject| {
        RESOLVE.with(|r| *r.borrow_mut() = Some(resolve));
    });
    let resolver = RESOLVE
        .with(|r| r.borrow_mut().take())
        .expect("Promise::new executor ran synchronously");
    (resolver, promise)
}
