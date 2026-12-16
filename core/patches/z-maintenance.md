# Engine maintenance backports

Apply `z-maintenance.patch` after the existing Polyform patches to Bambu Studio
[`56a57d00`](https://github.com/bambulab/BambuStudio/commit/56a57d00a591360cf41bf21383915ee5bf357be5).
The ordered manifest in `verified.json` records the patch and cumulative file hashes.
The source remains under the upstream AGPL license.

| Bambu Studio commit | Scope and adaptations |
| --- | --- |
| [`930fe938`](https://github.com/bambulab/BambuStudio/commit/930fe93851afbc76b1c64dd37d8728b6a9afc89c) | Check the object origin before sharing slices. |
| [`c046b215`](https://github.com/bambulab/BambuStudio/commit/c046b2155d8ce26b42d6a87e7633b833f825c0ea) | Identify every instance in conflict checks. Also check two copies of one object without a tower, move the last set of paths, and read the concurrent result after the workers join. |
| [`2273faba`](https://github.com/bambulab/BambuStudio/commit/2273faba1db5df289d62bb06884547c632bb9768) | Keep feed capacities available for automatic grouping. The offline test adapts the upstream constant and banded filament fixture. |
| [`e8a12d22`](https://github.com/bambulab/BambuStudio/commit/e8a12d22e4e18f06a61419e99564abd068033fc6) | Ignore an AMS position without a nozzle. Keep the independent variant assertion. |
| [`672879c4`](https://github.com/bambulab/BambuStudio/commit/672879c423810ca67c8af71f0c1bfe7c668673e4) | Resize the flow map with the filament map in the preset bundle. |
| [`d061fd02`](https://github.com/bambulab/BambuStudio/commit/d061fd02390fd69108ffaed4b3939ae8c0a0f184) | Apply the first-layer nozzle temperature transition once per filament and reset it for sequential objects. |
| [`e6dcf44e`](https://github.com/bambulab/BambuStudio/commit/e6dcf44ecbe46cdc355db1c4b0caf9e75f0e460f) | Reissue bridge fan pre-start commands at object boundaries. |
| [`7b803f72`](https://github.com/bambulab/BambuStudio/commit/7b803f72d050813f2ac92fa372241c8a80e8ac50) | Track printed tower layers, dense support depth, contact, solid fill and retraction order. Adapt the five flow call sites to the older 0.2 mm bridge calculation. Limit the height by actual clearance only on compacted towers. |
| [`1238eaf2`](https://github.com/bambulab/BambuStudio/commit/1238eaf220d5ccf7d362097500d8ef9a2404d223) | Compare shrinkage compensation for the materials used by the painted object. |
| [`41c54035`](https://github.com/bambulab/BambuStudio/commit/41c540358015248e207054456c33801624306ccf) | Keep an explicit zero bottom support gap. |
| [`119d51b3`](https://github.com/bambulab/BambuStudio/commit/119d51b3b6cf3f5e6e40d0f1f137321543892dd3) | Restore narrow organic support. |
| [`08a2a4eb`](https://github.com/bambulab/BambuStudio/commit/08a2a4eb38def6304ce71307b192504ee8e815aa) | Rank automatic support materials and fallbacks. Skip the mixed-only SupportMergePlan changes and retain neutral rankings for mixed-diameter jobs. |
| [`61135394`](https://github.com/bambulab/BambuStudio/commit/61135394b370f8b0795c7d5b613cd9df14f5cf50) | Improve classic tree support and minimum spanning tree calculations. |
| [`2d5a9d73`](https://github.com/bambulab/BambuStudio/commit/2d5a9d73b1aa92b8f5981004951e9ef74e008eae) | Improve normal support generation. |
| [`847cd831`](https://github.com/bambulab/BambuStudio/commit/847cd831d31987c1ed76a1bf9d0a5a95a9ef6871) | Add embedded seam headroom to the process preset and seam planner. The engine default stays at zero. |
| [`8a5bf13d`](https://github.com/bambulab/BambuStudio/commit/8a5bf13d597f7278cafbf1bb71bdcec12c2e2d4b) | Keep embedded seams on the chosen point during smoothing. |
| [`63647cc7`](https://github.com/bambulab/BambuStudio/commit/63647cc75b53bdcf65e6b43280e905a21f90dd56) | Add the print warning for noisy sparse infill on printers that handle hotends as extruders. |
| [`31a58c2b`](https://github.com/bambulab/BambuStudio/commit/31a58c2b19f9d7a7bc30292bd505fa71cf2dee4e) | Use the emitted acceleration threshold of 10,000 mm/s². |
| [`7f9256a7`](https://github.com/bambulab/BambuStudio/commit/7f9256a752a82d11bc6eecbae1f8a18c330f916b) | Use the default-enabled cross_part_color_penetration option and per-part override precedence. The implementation comes from the tagged source below. |
| [`502c8153`](https://github.com/bambulab/BambuStudio/commit/502c815382ca99e7412d68545a91b3fc0929f296) | Recognize zero-normal binary STL by the facet count and exact file size. |
| [`b239d9d4`](https://github.com/bambulab/BambuStudio/commit/b239d9d46917f87e22e219a3071c915b04dbdb70) | Validate paint split edges before splitting a triangle. |
| [`211e4497`](https://github.com/bambulab/BambuStudio/commit/211e4497b37cabce91e8cc64bf078f20ea7ec844) | Guard absent materials in cut, conversion and segmentation. This follow-up postdates 2.9.2.65. |
| [`23880bf6`](https://github.com/bambulab/BambuStudio/commit/23880bf623e982d87cd9ac5ffd94a22093774487) | Initialize the organic support pattern used for grouping. This follow-up postdates 2.9.2.65. |

The paint change also uses the implementation from
[2.9.2.65](https://github.com/bambulab/BambuStudio/tree/7aff212e8ab491fb29065973e65de5e5fe0918b8/src/libslic3r).
`MultiMaterialSegmentation.cpp` clips top and bottom projections to the source
volume when penetration is disabled. `PrintObject.cpp`, `PrintObjectSlice.cpp`
and `Layer.cpp` limit the shadow cast by that part on adjacent surfaces.
The pinned multi-diameter segmentation and depth calculations stay in place.
Desktop placement and seam availability are transcribed separately in the
settings generators. The two process keys are `cross_part_color_penetration`
and `seam_embedded_headroom`.
