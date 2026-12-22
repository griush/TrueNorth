#+build linux
package gpu

// Buffers and pipelines.

import "base:runtime"
import hm "core:container/handle_map"
import "core:log"
import "core:strings"
import vk "vendor:vulkan"

when FORGE_GPU == "vulkan" {

@(private)
_Buffer :: struct {
	handle:  Buffer,
	buffer:  vk.Buffer,
	memory:  vk.DeviceMemory,
	bytes:   []byte,
	address: Address,
}

@(private)
_Pipeline :: struct {
	handle:   Pipeline,
	pipeline: vk.Pipeline,
}

// Only swapchain images for now, which are owned by the swapchain.
@(private)
_Texture :: struct {
	handle: Texture,
	image:  vk.Image,
	view:   vk.ImageView, // how to interpret the image; most of Vulkan wants this rather than the image
}

@(private)
_buffer_create :: proc(device: ^Device, size: int) -> (handle: Buffer, err: Error) {
	d := &device.backend

	b: _Buffer
	defer if err != nil { _buffer_free(d, &b) }

	_check(vk.CreateBuffer(d.logical, &vk.BufferCreateInfo{
		sType = .BUFFER_CREATE_INFO,
		size  = vk.DeviceSize(size),
		usage = {.STORAGE_BUFFER, .SHADER_DEVICE_ADDRESS},
	}, nil, &b.buffer)) or_return

	// A buffer starts without memory, and says which of the device's memory types it can live in.
	requirements: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(d.logical, b.buffer, &requirements)

	// HOST_VISIBLE: the CPU can map it. HOST_COHERENT: writes reach the GPU without explicit flushes.
	// DEVICE_LOCAL: on the graphics card. All three together is also known as "resizable BAR".
	memory_type, found := _find_memory_type(d, requirements.memoryTypeBits, {.HOST_VISIBLE, .HOST_COHERENT, .DEVICE_LOCAL})
	if !found {
		memory_type, found = _find_memory_type(d, requirements.memoryTypeBits, {.HOST_VISIBLE, .HOST_COHERENT})
	}
	if !found {
		return {}, .Out_Of_Memory
	}

	// TODO: drivers allow as few as 4096 allocations. Take buffers from larger blocks before we have many.
	_check(vk.AllocateMemory(d.logical, &vk.MemoryAllocateInfo{
		sType           = .MEMORY_ALLOCATE_INFO,
		pNext           = &vk.MemoryAllocateFlagsInfo{
			sType = .MEMORY_ALLOCATE_FLAGS_INFO,
			flags = {.DEVICE_ADDRESS},
		},
		allocationSize  = requirements.size,
		memoryTypeIndex = memory_type,
	}, nil, &b.memory)) or_return
	_check(vk.BindBufferMemory(d.logical, b.buffer, b.memory, 0)) or_return

	mapped: rawptr
	_check(vk.MapMemory(d.logical, b.memory, 0, vk.DeviceSize(vk.WHOLE_SIZE), {}, &mapped)) or_return
	b.bytes = ([^]byte)(mapped)[:size]

	b.address = Address(vk.GetBufferDeviceAddress(d.logical, &vk.BufferDeviceAddressInfo{
		sType  = .BUFFER_DEVICE_ADDRESS_INFO,
		buffer = b.buffer,
	}))

	ok: bool
	if handle, ok = hm.add(&d.buffers, b); !ok {
		return {}, .Out_Of_Handles
	}
	return handle, nil
}

@(private)
_buffer_destroy :: proc(device: ^Device, handle: Buffer) {
	d := &device.backend
	_buffer_free(d, _get_buffer(d, handle))
	hm.remove(&d.buffers, handle)
}

@(private)
_buffer_free :: proc(d: ^_Device, b: ^_Buffer) {
	vk.DestroyBuffer(d.logical, b.buffer, nil)
	vk.FreeMemory(d.logical, b.memory, nil) // also unmaps it
}

@(private)
_buffer_bytes :: proc(device: ^Device, handle: Buffer) -> []byte {
	return _get_buffer(&device.backend, handle).bytes
}

@(private)
_buffer_address :: proc(device: ^Device, handle: Buffer) -> Address {
	return _get_buffer(&device.backend, handle).address
}

@(private="file")
_get_buffer :: proc(d: ^_Device, handle: Buffer) -> ^_Buffer {
	b, ok := hm.get(&d.buffers, handle)
	assert(ok, "invalid or destroyed buffer")
	return b
}

@(private="file")
_find_memory_type :: proc(d: ^_Device, allowed: u32, flags: vk.MemoryPropertyFlags) -> (index: u32, ok: bool) {
	for i in 0..<d.memory.memoryTypeCount {
		if allowed & (1 << i) != 0 && flags <= d.memory.memoryTypes[i].propertyFlags {
			return i, true
		}
	}
	return
}

@(private)
_pipeline_create :: proc(device: ^Device, desc: Pipeline_Desc) -> (handle: Pipeline, err: Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	d := &device.backend

	module: vk.ShaderModule
	_check(vk.CreateShaderModule(d.logical, &vk.ShaderModuleCreateInfo{
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(desc.shader) * size_of(u32),
		pCode    = raw_data(desc.shader),
	}, nil, &module)) or_return
	defer vk.DestroyShaderModule(d.logical, module, nil) // only needed during creation

	stages := [?]vk.PipelineShaderStageCreateInfo{
		{
			sType  = .PIPELINE_SHADER_STAGE_CREATE_INFO,
			stage  = {.VERTEX},
			module = module,
			pName  = strings.clone_to_cstring(desc.vertex_entry, context.temp_allocator),
		},
		{
			sType  = .PIPELINE_SHADER_STAGE_CREATE_INFO,
			stage  = {.FRAGMENT},
			module = module,
			pName  = strings.clone_to_cstring(desc.fragment_entry, context.temp_allocator),
		},
	}

	formats: [MAX_COLOR_TARGETS]vk.Format
	blends:  [MAX_COLOR_TARGETS]vk.PipelineColorBlendAttachmentState
	for format, i in desc.color_formats {
		formats[i] = _FORMATS[format]
		blends[i]  = {colorWriteMask = {.R, .G, .B, .A}} // overwrite, no transparency
	}

	// "Dynamic" state is set by commands instead of being fixed in the pipeline.
	dynamic_states := [?]vk.DynamicState{.VIEWPORT, .SCISSOR}

	pipeline: vk.Pipeline
	_check(vk.CreateGraphicsPipelines(d.logical, 0, 1, &vk.GraphicsPipelineCreateInfo{
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &vk.PipelineRenderingCreateInfo{
			sType                   = .PIPELINE_RENDERING_CREATE_INFO,
			colorAttachmentCount    = u32(len(desc.color_formats)),
			pColorAttachmentFormats = raw_data(&formats),
		},
		stageCount          = len(stages),
		pStages             = raw_data(&stages),
		// Empty: shaders fetch vertices through a pointer, not through fixed hardware state.
		pVertexInputState   = &vk.PipelineVertexInputStateCreateInfo{
			sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
		},
		pInputAssemblyState = &vk.PipelineInputAssemblyStateCreateInfo{
			sType    = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
			topology = .TRIANGLE_LIST,
		},
		pViewportState      = &vk.PipelineViewportStateCreateInfo{
			sType         = .PIPELINE_VIEWPORT_STATE_CREATE_INFO,
			viewportCount = 1,
			scissorCount  = 1,
		},
		pRasterizationState = &vk.PipelineRasterizationStateCreateInfo{
			sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
			polygonMode = .FILL,
			lineWidth   = 1,
		},
		pMultisampleState   = &vk.PipelineMultisampleStateCreateInfo{
			sType                = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
			rasterizationSamples = {._1},
		},
		pColorBlendState    = &vk.PipelineColorBlendStateCreateInfo{
			sType           = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
			attachmentCount = u32(len(desc.color_formats)),
			pAttachments    = raw_data(&blends),
		},
		pDynamicState       = &vk.PipelineDynamicStateCreateInfo{
			sType             = .PIPELINE_DYNAMIC_STATE_CREATE_INFO,
			dynamicStateCount = len(dynamic_states),
			pDynamicStates    = raw_data(&dynamic_states),
		},
		layout              = d.pipeline_layout,
	}, nil, &pipeline)) or_return

	ok: bool
	if handle, ok = hm.add(&d.pipelines, _Pipeline{pipeline = pipeline}); !ok {
		log.error("Too many pipelines")
		vk.DestroyPipeline(d.logical, pipeline, nil)
		return {}, .Out_Of_Handles
	}
	return handle, nil
}

@(private)
_pipeline_destroy :: proc(device: ^Device, handle: Pipeline) {
	d := &device.backend
	vk.DestroyPipeline(d.logical, _get_pipeline(d, handle).pipeline, nil)
	hm.remove(&d.pipelines, handle)
}

@(private)
_get_pipeline :: proc(d: ^_Device, handle: Pipeline) -> ^_Pipeline {
	p, ok := hm.get(&d.pipelines, handle)
	assert(ok, "invalid or destroyed pipeline")
	return p
}

@(private)
_get_texture :: proc(d: ^_Device, handle: Texture) -> ^_Texture {
	t, ok := hm.get(&d.textures, handle)
	assert(ok, "invalid or destroyed texture")
	return t
}

}
