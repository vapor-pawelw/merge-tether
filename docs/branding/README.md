# MergeTether icon

A navy owl watches over a page of code on a coral background. Its yellow eyes look down at the page.

## Artwork

- The [iOS master](../../iOS/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png) is an opaque 1024 × 1024 square. iOS masks the corners.
- The [Mac catalog](../../Resources/Assets.xcassets/AppIcon.appiconset) uses the full owl from 64 px up. The largest export places an 824 px continuous rounded square on a transparent 1024 px canvas.
- The 16 and 32 px Mac exports use a separate drawing of the head. The eyes and beak are larger and the page is omitted to keep the face legible. The tiles are 14 and 26 px wide respectively.
- The [README image](../images/mergetether-icon.png) is a copy of the largest Mac icon.
- The [18 pt menu bar drawing](../../Sources/Views/MenuBarLogo.swift) uses a system-tinted template with closed eyes when no action is pending. When an item needs attention, the owl turns orange and looks down at the card. The eyes change shape so the two states are distinguishable without color.

## Generation

The original illustration was a navy owl with golden eyes on a pistachio background. Codex’s built-in image tool recolored it using the prompt below. The small Mac icons and menu bar states were drawn separately with Core Graphics.

### Selected prompt

> Use case: precise-object-edit. App icon production art for MergeTether. Image 1 is the edit target. Perform only a careful color regrade of this exact graphic. Preserve the existing owl design, silhouette, positioning and scale with near pixel-for-pixel fidelity. A tiny refresh towards a more contemporary graphic icon, keeping the characteristic printed charm, with livelier colors, a little less pastel and gentle gradients in select places.
>
> Recolor the background to a lively, warm coral-vermilion, with a single soft color transition from bright, juicy apricot-orange #FF9952 at upper left to clear poppy coral #FF5857 at bottom-right. Warm and vibrant, but restrained enough to support the owl. Keep the owl extremely dark ink navy, with just a hint of richer blue at the top. The eyes are zestful golden yellow, with a trace of warmer mango yellow at their base, and the beak a punchy mandarin orange. The paper is warm white with a subtle cream undertone.
>
> Keep exactly the two pointed ear tufts, two large circular eyes with flat solid navy pupils looking down towards the card, triangular beak, two wing shapes with their narrow negative space slots, the little folded-corner paper snuggled in the owl's wings. Keep the dark code mark on the paper exactly "</>" in its present bold geometry and placement. Keep the perfectly balanced original composition and all negative spaces. Preserve very slight tactile print grain, finer and cleaner than the reference. All color transitions should be smooth, slight and confined to their graphic shapes. Flat 2D color art with hard crisp edge boundaries. No new shapes, no 3D, no strokes, no dots or highlights on pupils, no drop shadows, reflections, gloss, bevels, scenery, lettering or glow. No outer tile, border or premade rounded corners. Single square, full-bleed, opaque 1:1 graphic extending to all four SHARP corners.
