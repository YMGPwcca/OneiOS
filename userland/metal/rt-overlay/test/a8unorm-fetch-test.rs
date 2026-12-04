
/// 0032: under the identity domains, an `A8Unorm` `[[color(0)]]` fetch is lowered through
/// `pushed_texel`, whose sampled view already carries `(0, 0, 0, R)`. A second `alpha_in_red`
/// shuffle (`[0, 1, 2, 4]`) collapses it to `(0, 0, 0, 0)`; the fixed lowering emits none.
#[test]
fn a8unorm_framebuffer_fetch_is_not_double_swizzled() {
    let (Some(io), Some(fetch)) = (fixture("stage_io"), fixture("exf_fetch_blend")) else {
        return;
    };
    let function = |bytes: &[u8], name: &str| {
        StageSource::Function(FunctionDescriptor::new(
            (Library::from_air(bytes).expect("library").function(name)).expect(name),
        ))
    };
    let mut desc = description("lavapipe");
    // The A750/A8xx case: no native A8_UNORM, so Metal's alpha lives in an R8 image's red.
    desc.formats.formats.remove(&vk::Format::A8_UNORM);
    let dev = Device::from_queries(desc, DevicePolicy::default()).expect("identity device");
    let mut d = RenderPipelineDescriptor::new(function(&io, "stage_io_vertex_position"));
    d.fragment = Some(function(&fetch, "exf_fetch_blend"));
    d.color_attachments[0] = Some(ColorAttachmentDescriptor::new(metal::PixelFormat::A8Unorm));
    let pipe = dev
        .compile_render_pipeline(&d, &Budget::standard())
        .expect("the A8Unorm fetch pipeline");
    let fragment = pipe
        .stages
        .iter()
        .find(|s| s.stage == vk::ShaderStage::FRAGMENT)
        .expect("a fragment stage");
    if let Ok(dir) = std::env::var("M2V_DUMP_SPIRV") {
        std::fs::write(std::path::Path::new(&dir).join("a8unorm_fetch.spv"),
            fragment.spirv.iter().flat_map(|w| w.to_le_bytes()).collect::<Vec<u8>>())
            .expect("dump");
    }
    // OpVectorShuffle is 79; the literals after (type, result, v1, v2) are the component mask.
    let mut masks = Vec::new();
    let mut i = 5usize; // skip the SPIR-V header
    while i < fragment.spirv.len() {
        let word = fragment.spirv[i];
        let opcode = word & 0xffff;
        let count = (word >> 16) as usize;
        assert!(count > 0 && i + count <= fragment.spirv.len(), "malformed SPIR-V");
        if opcode == 79 && count >= 9 {
            masks.push(fragment.spirv[i + 5..i + count].to_vec());
        }
        i += count;
    }
    assert!(
        !masks.iter().any(|m| m == &[0, 1, 2, 4]),
        "A8Unorm fetch is double-swizzled: masks {masks:?}"
    );
}
