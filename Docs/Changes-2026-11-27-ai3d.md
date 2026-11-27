# AI 3D (visionOS theater), 2026-11-27

Real-time 2D → stereo on the theater screen, switchable and adjustable.

## Pipeline (per new video frame, all in TheaterScene.pullFrame)
1. `depthDownsample` (Shaders.metal) shrinks the sRGB colour texture (from the mip ≈ 512 px wide) into a
   512×288 BGRA CVPixelBuffer (gamma-encoded).
2. `DepthEstimator` (DepthEstimator.swift) runs `ZipDepth.mlpackage` (CoreML, `.cpuAndNeuralEngine`) on a
   private queue, at most 30 maps/s and one at a time; busy frames are skipped, the picture never waits.
   Post-process: 2nd/98th percentile range from a histogram, time-based EMA (τ = 30 ms … 0.5 s from
   Smoothing; range τ ×5), scene-cut reset when the mean change > 0.22. Publishes Float16.
3. The main actor uploads the newest map into an r16Float texture.
4. `stereoWarp` writes a side-by-side rgba16Float texture (2W×H, mips): backward-search DIBR,
   24 steps, nearest surface wins, effect fades over 3 % at the left/right edges.
   halfSep = 0.5 × 1 % × 3D Depth; convergence = 1 − Pop-Out.
5. `Resources-visionOS/StereoScreen.usda`: ShaderGraph unlit material; Camera Index Switch gives each eye
   its half (`ND_realitykit_geometry_switch_cameraindex_color3`), the edge mask drives opacity.
   The screen swaps between this and the plain UnlitMaterial; the floor reflection stays mono.

## Settings (RenderOptions, saved)
theater3D (off by default), theater3DDepth 0–3 (1), theater3DPop 0–1 (0.4), theater3DSmooth 0–1 (0.3).
UI: Screen panel → new "AI 3D" section (toggle, three sliders, Reset 3D); dock "AI 3D" button in the
space group. `theater3DUnavailable` (not saved) shows a note if the model/material/kernels fail.

## Model
`Tools/convert_zipdepth_coreml.py`: npu checkpoint, the export.py static-shape patches, traced, mlprogram
FP16, iOS17 target, input `image` (RGB 512×288, ×1/255), output `depth` 1×1×288×512 Float16 (larger = nearer).
Ops: conv/relu/pool/upsample/elementwise only. Converted on Linux with coremltools 9.0 (MIL storage libs
built locally) and torch 2.15 (untested combination for coremltools); outputs were not checked against torch
on device. 12 MB. visionOS target only (project.yml `sources: Resources-visionOS`).

## Licence
ZipDepth code and weights are MIT (LICENSE-ZipDepth.txt, About → Components, NOTICE.md). It was distilled
from Depth Anything V2 Large pseudo-labels (that model's weights are CC-BY-NC-4.0) — get a legal check before
selling.

## Unverified (no Apple toolchain here)
- Shaders.metal not compiled; StereoScreen.usda node ids/inputs (camera index switch, ND_image) and v orientation.
- ShaderGraphMaterial.faceCulling, MaterialParameters `.textureResource`, kCVMetalTextureUsage attribute.
- Whether XcodeGen adds the .mlpackage as a compiled model (should produce ZipDepth.mlmodelc in the bundle).
- GPU cost of stereoWarp at 4K (2× width × 24 taps); ANE latency of the model.
