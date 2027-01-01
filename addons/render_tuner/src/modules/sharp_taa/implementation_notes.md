# Sharp TAA implementation notes

How this module works, how it differs from Godot's TAA, and where its methods
come from. For the module contract RTG expects, see `design_notes.md` at the
repository root.

Sharp TAA is its own temporal resolve, written for dense, thin foliage. It is
not a port of one published implementation, and it does not sharpen the result
of Godot's TAA: it replaces the blending and borrows only the inputs.

| Part | Done by |
| --- | --- |
| Shift the camera by a fraction of a pixel each frame (jitter), draw motion vectors | Godot |
| Blend the frame with earlier ones | Sharp TAA |
| Sharpen the result | Sharp TAA |

An addon can't easily do the first part, so `use_taa` has to be on. The
module turns it on while it is active, and off again if it turned it on.

## Frame

1. Godot renders the jittered frame and the motion vectors, wind included.
2. Before the transparent pass, `sharp_taa_snapshot.glsl` copies color and depth.
   An effect runs at one point of the frame only, so this is a second effect, the
   `companion` that RTG adds along with the module.
3. The effect runs at `EFFECT_CALLBACK_TYPE_POST_TRANSPARENT`, right before
   Godot's TAA. It reads the raw frame, before any temporal blending.
4. `sharp_taa_resolve.glsl` blends the frame into the module's own history.
5. `sharp_taa_finish.glsl` sharpens the history into the color buffer. It then
   sets every motion vector to (4, 4), which points off the screen.
6. Godot's TAA still runs. It finds no history on the screen and passes the
   frame on. Tonemapping and the rest follow as usual.

Step 6 is not entirely neutral: where a pixel stands out from its neighbors,
Godot's flicker reduction still mixes in some of the 3x3 average. The finish
pass adds that much contrast beforehand.

Motion vectors are overwritten, so a later effect can't use them.

With FSR 2 or MetalFX Temporal scaling, the view has no TAA to replace and the
module does nothing.

## Resolve pass

- **New frame**: the 3x3 pixels are filtered around the pixel's center, with
  the jitter taken out (Gaussian). Pixels without a history use a softer
  filter, as they have only their neighbors to smooth them.
- **Motion**: the motion vector of the nearest surface in the 3x3, so edges
  move with their object. Reverse-Z: the nearest has the largest depth.
- **Missing motion vectors**: some pixels have none, see below. They take the
  motion of a point that stands still, from the depth and the camera's movement.
- **History**: Catmull-Rom in five taps.
- **Color clipping**: the history is clipped to the mean and the spread of the
  3x3 colors, in YCoCg, towards the mean (`history_tolerance`, in standard
  deviations).
- **Uncovered pixels**: the camera's movement tells how far away the point was
  a frame ago. When nothing at that distance was there, the history is
  dropped (`depth_tolerance`, relative). The slope of the surface is allowed
  for, or the ground near the camera would fail. The test fades in between
  0.5 and 2.5 pixels of motion: a still image doesn't need it, and the jitter
  would make thin things fail it.
- **Blend**: each pixel counts its frames and averages them evenly, up to
  `max_frames`. The limit falls to `motion_frames` at 8 pixels of motion per
  frame.
- **Weighting**: colors are compressed by their largest channel before they are
  averaged, so single bright pixels don't flicker.

The distance test matters most for grass. When the camera walks, each blade
uncovers another one behind it. Averaging both is what blurs foliage. Starting
over keeps it sharp, at the cost of some grain in motion.

## Missing motion vectors

Godot draws motion vectors in the opaque pass only. Where nothing drew one, the
buffer holds exactly zero, which reads as "did not move on the screen". With a
moving camera, the history then sticks to the screen and smears. That happens to
the sky, and to materials that write depth but are drawn in the transparent pass,
which hide the opaque surface behind them. Leaves with alpha antialiasing are the
common case.

| Drawn as | Motion vector | In `StandardMaterial3D` | In a shader |
| --- | --- | --- | --- |
| Opaque pass | Its own | Alpha Scissor, Alpha Hash, distance fade by dither | `ALPHA_SCISSOR_THRESHOLD`, `ALPHA_HASH_SCALE`, `discard` |
| Transparent pass, writes depth | Zero | Alpha Antialiasing (Edge Blend or Edge Clip), Depth Pre-Pass | `ALPHA_ANTIALIASING_EDGE`, `depth_prepass_alpha` |
| Transparent pass, writes depth only when drawn | That of the surface behind | Depth Draw Always with transparency | `depth_draw_always`, as most water |
| Transparent pass, no depth | That of the surface behind | Alpha, blend modes other than Mix, No Depth Test, Depth Draw Never, proximity fade, pixel alpha distance fade, refraction | `ALPHA` alone, `hint_screen_texture`, `hint_depth_texture` |

Read back from the motion vector buffer in Godot 4.3 and 4.8. The render mode
`alpha_to_coverage` changes nothing on its own; writing `ALPHA_ANTIALIASING_EDGE`
does, with or without it. FSR 2 doesn't have the problem with what stands still:
Godot has it derive the motion from depth there.

Where the vector is exactly zero, the resolve pass works out the motion of a
still point instead. An object that moves with the camera, like a held item or
the hair of a followed character, has zero too, and rightly so. Of the two
places in the history, the pass takes the one that fits the pixel better: by
distance first, then by color.

A surface that writes depth when it is drawn, like water, chooses the same way:
between the motion of a still point at its depth and that of the ground behind it.

## Transparent things

Waves, smoke, or leaves in the wind move on their own, and no motion vector says
so. The snapshot from before the transparent pass shows where something
transparent was drawn, and how much of the pixel it changed. To that degree:

- The history is clipped tighter: to 1 standard deviation, or 1.25 for leaves.
- The less the history looks like the frame, the fewer frames it counts for. What
  stands still keeps its history and stays steady; what moves starts over.

This is the idea of the reactive mask in FSR 2, with the history itself telling
how much to react. Leaves, known by their zero motion vector, react less, as they
flicker sooner.

A compositor effect of another addon that changes the color between the two
points counts as transparent too.

Smear against a supersampled image (lower is better), at 720p with a camera
walking forward:

| | Godot TAA | Sharp TAA without | Sharp TAA |
| --- | --- | --- | --- |
| Lake, `depth_draw_always` | 0.96 | 1.53 | 0.47 |
| Test water with refraction | 2.46 | 3.46 | 1.23 |
| Alpha blended | 1.08 | 1.31 | 1.19 |
| Leaves in wind, alpha antialiasing | 2.71 | 2.76 | 2.02 |
| Leaves in wind, scissor | 2.17 | 1.77 | 1.77 |

The cost is some shimmer on still water and leaves of that kind.

## Finish pass

- The kernel of RCAS, on Reinhard-compressed colors.
- Never fed back into the history, so it can't build up.
- Scaled by the pixel's frame count, full from five frames: before, it would
  sharpen noise.
- Limited to near the range of the neighbors, as single pixels would glow in
  HDR.

## Differences from Godot's TAA

Compared with `taa_resolve.glsl` of Godot 4.8, which is based on Spartan
Engine's. Both average up to 16 frames and use variance clipping.

| | Godot | Sharp TAA |
| --- | --- | --- |
| New frame | The jittered pixel as it is | 3x3 filter that takes the jitter out |
| Share of the new frame | 1/16, adjusted for flicker and uncovered pixels | 1/n for the n-th frame of a pixel |
| Fast motion | Same share | About 3 frames |
| Motion vector | The pixel's own | The nearest surface's in the 3x3 |
| No motion vector | History sticks to the screen | The motion of a still point, from depth |
| Transparent things | Not treated | The history counts less the less it fits |
| Uncovered pixels | Compares the motion with the last frame's, weakly | Compares the distance |
| Color clipping | RGB; the box shrinks to nothing as motion grows | YCoCg; same tolerance at any speed |
| Sharpening | None | RCAS kernel, on the output only |

Godot picks a "closest" velocity too, but only to size the clipping box. It
looks for the smallest depth, which is the farthest surface with reverse-Z.

## Relation to the AO temporal filter

`modules/shared/ao_temporal.glsl` shares the recipe (reprojected history, frame
count, clipping, distance test) but no code. It averages the noise of one
occlusion value, follows the camera's motion only, and needs neither jitter nor
TAA. Both can be on together.

## Textures

Per view, created in the view's render buffers:

| Name | Format | Holds |
| --- | --- | --- |
| `color_a`, `color_b` | RGBA16F | Color; frames accumulated in alpha |
| `depth_a`, `depth_b` | R32F | Distance from the camera plane |
| `snapshot` | RGBA16F | Color before the transparent pass; depth in alpha |

One of each pair is read and the other written, taking turns. Godot drops them when
the view changes size. The history also starts over after a frame in which the
view was not drawn.

## Measurements

Dense foliage at 1440p with contact shadows, a still camera, Godot 4.8. Flicker
is the change from frame to frame (lower is better), detail is the fine contrast
of the image (higher is sharper; without AA it includes the aliasing).

| | Flicker | Detail | GPU | VRAM |
| --- | --- | --- | --- | --- |
| No AA | 12.1 | 29.3 | 13.2 ms | 1931 MB |
| Godot TAA | 3.6 | 10.0 | 15.3 ms | 2021 MB |
| FSR 2, native, full sharpness | 5.6 | 17.2 | 16.9 ms | 2275 MB |
| Sharp TAA | 3.0 | 14.7 | 16.1 ms | 2111 MB |

Walking through grass, about 30% of the fine detail is kept, compared with 12%
for Godot's TAA and 40% for FSR 2.

## Sources

- Color clipping: Marco Salvi (NVIDIA), "An Excursion in Temporal
  Supersampling", GDC 2016. Godot's TAA uses it too.
- Brightness weighting: Brian Karis (Epic Games), "High Quality Temporal
  Supersampling", SIGGRAPH 2014. Unreal Engine 4's TAA, which most modern
  versions build on.
- Sharpening: the kernel of AMD's RCAS, part of FSR.
- The distance test, the frame count per pixel, the nearest motion vector and
  Catmull-Rom history sampling are common practice, without one clear source.
