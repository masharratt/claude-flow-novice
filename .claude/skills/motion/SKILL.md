---
name: motion
description: "Animate app UI with the Motion library (motion.dev, npm `motion`, import from `motion/react`; formerly framer-motion). Use for React or JS UI animation, existing framer-motion code, enter/exit, list, layout and page transitions, shared-element transitions, gestures (hover, tap, drag), scroll effects (progress, parallax, reveal), springs, reduced motion and animation bundle size. NOT for video, use /hyperframes."
version: 1.0.0
tags: [animation, react, motion, framer-motion, ui]
status: production
---

# Motion (React and JS UI animation)

Docs: https://motion.dev/docs (every page also at `<url>.md`; index https://motion.dev/llms.txt). Check the installed version before using an API; this skill was written against Motion 15.

## Step 0: inspect the project first
- `grep -E '"(motion|framer-motion)"' package.json`; grep imports for `framer-motion` and `motion/react`.
- Match what is installed. Do not add a second animation library.
- Code already on CSS transitions, or a trivial hover/fade? See "When plain CSS is enough".

## Install and import
- New code: `npm i motion`, then `import { motion, AnimatePresence } from "motion/react"`.
- `framer-motion` is the same library under its old name and still works. Its imports come from `"framer-motion"`.
- Both installed: switch every `from "framer-motion"` to `from "motion/react"`, then `npm rm framer-motion`. Mixed imports split context (`MotionConfig`, `AnimatePresence`, `LayoutGroup`) and duplicate the bundle.
- Vanilla JS: `import { animate, scroll, stagger } from "motion"`.
- Next.js App Router: add `"use client"`, or `import * as motion from "motion/react-client"` in server files (no hooks there).
- Needs React 18.2+. `AnimateView` needs React 19.3+.
- Upgrades: `references/migration.md`.

## Core: animate, initial, exit
- `<motion.div initial={{opacity:0,y:8}} animate={{opacity:1,y:0}} exit={{opacity:0}} transition={{duration:0.25}} />`.
- Animate `x`, `y`, `scale`, `rotate`, `opacity`. Prefer these over `left`/`width`/`height`.
- `initial={false}` skips the mount animation.
- Set `transform` values through `animate`/`style`, never the CSS `transform` string, or Motion's values fight it.
- Per-property transitions: `transition={{ default:{type:"spring"}, opacity:{ease:"linear"} }}`.
- Set an app-wide default once with `<MotionConfig transition={{...}}>`.

## Variants and stagger
- Define `const v = { hidden:{opacity:0}, show:{opacity:1, transition:{ delayChildren: stagger(0.08) }} }`. `stagger` imports from `"motion"` (also re-exported by `motion/react`).
- Parent: `variants={v} initial="hidden" animate="show"`. Children: only `variants={childV}`. Labels propagate down; children must NOT set their own `initial`/`animate`.
- `whileInView="show"` on the parent also drives children.
- Dynamic variants: `custom={i}` plus `show: (i) => ({...})`.
- Orchestration detail: `references/animation-api.md`.

## AnimatePresence (exit animations)
- Wrap the conditionally rendered `motion` child directly. The child needs a stable unique `key` and an `exit`.
- `{show && <motion.div key="m" exit={{opacity:0}} />}` inside `<AnimatePresence>`.
- Changing `key` gives slideshow and route-swap effects.
- `mode="wait"`: one child at a time, enter after exit. `mode="popLayout"`: exiting node leaves flow so siblings reflow; pair with `layout`; custom child components must forward `ref`.
- Pass data into exiting children with `custom` + `usePresenceData()`. Custom async cleanup: `usePresence()`.
- AnimatePresence must stay mounted; put the condition INSIDE it, not around it.
- Exiting children get `inert` (Motion 15). Tests that click an exiting element must wait.
- Router page transitions: key the child by pathname. Framework-specific traps: `references/animation-api.md`.

## Layout and shared elements
- `layout` on a `motion` element animates size/position changes caused by any React re-render (reorder, expand, flex/grid change).
- `layoutId="x"` on two elements (never mounted together, or via AnimatePresence) animates one into the other: tabs underline, card to modal.
- `layout="position"` for images/text whose aspect ratio changes (stops stretching).
- Set `borderRadius`/`boxShadow` via `style` so distortion is corrected.
- Scrollable ancestor: `layoutScroll` on it. Fixed-position ancestor: `layoutRoot`.
- `<LayoutGroup>` syncs layout across siblings that rerender separately (accordions). `<LayoutGroup id>` namespaces repeated `layoutId`s.
- Reorder lists: `Reorder.Group` / `Reorder.Item`.
- More: `references/layout.md`.

## Gestures
- `whileHover`, `whileTap`, `whileFocus`, `whileDrag`, `whileInView` take a target or variant label. Hover is ignored on touch devices.
- Drag: `drag` (or `"x"`/`"y"`), `dragConstraints={ref|{left,right,top,bottom}}`, `dragElastic`, `dragSnapToOrigin`. Cursor-following: `dragMomentum={false}`.
- Handlers: `onTap`, `onHoverStart/End`, `onDragEnd(e, info)` (`info.offset`, `info.velocity`).
- A draggable inside a scroll container: `dragListener={false}` + `useDragControls`, or set `touch-action` in CSS.
- Gesture and keyboard parity: `whileFocus`/`whileTap` must not be the only cue.

## Scroll
- Triggered (play once when visible): `whileInView={{opacity:1}} viewport={{once:true, amount:0.3}}`, or `useInView(ref,{once:true})` for state.
- Linked (value follows scroll): `const {scrollYProgress}=useScroll()` then `style={{scaleX: scrollYProgress}}`. Element-relative: `useScroll({target:ref, offset:["start end","end start"]})`. Scroll container: `container: ref`.
- Map ranges: `const y = useTransform(scrollYProgress,[0,1],[-80,80])`. Smooth it with `useSpring(y,{stiffness:100,damping:30})`.
- Pass motion values via `style`; they update without React re-renders. Never put them in `animate`.
- Parallax and scroll-jacking: disable under reduced motion.
- More: `references/scroll-gestures.md`.

## Springs vs tweens
- Default for physical properties (x, y, scale, rotate, layout) is a spring. Default for opacity/color is a tween.
- UI spring: `{type:"spring", visualDuration:0.4, bounce:0.2}`. Keep `bounce` at 0 to 0.25 for UI. `visualDuration` keeps velocity on interruption (use for gestures and re-triggered state).
- Physics form: `stiffness`, `damping`, `mass`. These override `bounce`/`duration`.
- Tween: `{duration:0.2, ease:"easeOut"}`, or a cubic-bezier array. Use for opacity, color, progress bars, anything that must not overshoot.
- Durations: micro-interactions 0.1 to 0.2s, enter/exit 0.2 to 0.35s, page/layout up to 0.5s. Exits shorter than enters.
- Spring on opacity or color overshoots outside 0..1 (visible flicker): give them a tween.

## Reduced motion (required)
Every animated UI must respect it. Do both:
1. Once at the app root: `<MotionConfig reducedMotion="user">`. Transforms and layout animations turn off; opacity/color still animate.
2. Where motion is the point (parallax, big slides, autoplay, looping): `const reduce = useReducedMotion()` and swap to an opacity-only variant or render static. `reducedMotion="always"`/`"never"` implements a per-user override.
- Never use motion as the only signal of state change.
- Plain CSS animations are not covered by MotionConfig. Add `@media (prefers-reduced-motion: reduce)` for those.
- Test with the OS/browser setting on (Playwright: `page.emulateMedia({reducedMotion:"reduce"})`).

## Performance
- Animate `transform` (x, y, scale, rotate) and `opacity`; they are compositor-friendly. Avoid animating `width`, `height`, `top`, `left`, `margin`, `box-shadow` blur. For size changes use `layout`.
- Motion values (`useMotionValue`, `useScroll`, `useTransform`) skip React renders. Do not mirror them into `useState`.
- Never create variants/transition objects inline inside a hot render if large: hoist constants.
- Long lists: animate only the visible/entering items; avoid `layout` on hundreds of nodes.
- Bundle: `motion` ~33kb first load. `LazyMotion` + `m` ~5kb initial:
  - `import { LazyMotion, domAnimation } from "motion/react"; import * as m from "motion/react-m"`
  - `<LazyMotion features={domAnimation} strict>` then `<m.div .../>`. `strict` throws if a `motion` component slips in.
  - Features: `domAnimation` (animate, variants, exit, hover/tap/focus), `domLayout`, `domDrag`, `domMax` (all; needed for drag + layout, or Reorder).
  - Async: `features={() => import("./features").then(r => r.default)}`.
- `useAnimate` mini (~3kb, WAAPI only) when imperative animation without components is enough.
- Import only what is used; do not `import *` from `motion/react`.

## Testing
- jsdom (Jest/Vitest) has no layout, no real timing, no WAAPI. It checks that the DOM renders, props and classes are right, and that exit elements get removed (give `AnimatePresence` time: `await waitFor`).
- Motion 15 loads `layout`/`drag` code lazily: in test setup `beforeAll(async()=>{ await preloadFeatures() })` (`import { preloadFeatures } from "motion/react"`).
- Disable animation in unit tests with `<MotionConfig reducedMotion="always">` or `transition={{duration:0}}` via a test wrapper. Do not mock `motion`.
- Layout, scroll, drag, positions and exit visuals need a real browser: Playwright, assert settled state (`toBeVisible`, `toHaveCSS`, bounding boxes after waiting), not mid-animation values. Use `/cfn-e2e` for suites in WSL2.
- Never snapshot mid-animation. Never use fixed sleeps; poll for the end state.
- Playwright can run with `reducedMotion:"reduce"` in config to make flows deterministic, and one explicit test with motion on.

## When plain CSS is enough
Use CSS `transition`/`@keyframes`, no library, when ALL hold:
- One state-to-state change (hover color, focus ring, fade-in on mount, spinner, accordion with fixed height or `grid-template-rows`).
- No exit animation after unmount, no shared/layout transition, no gesture or scroll-linked value, no spring or interruption continuity.
- Project has no Motion yet, and adding ~5-33kb buys nothing.
Native alternatives: `@starting-style` + `transition-behavior: allow-discrete` (enter/exit of `display`/popover/dialog), View Transitions API (`AnimateView` is Motion's React wrapper).
Keep Motion if the codebase already uses it; mixing styles in one component is worse than one extra `motion.div`.

## Pitfalls
- `exit` does nothing without `AnimatePresence`, or without a `key`, or when the condition is outside it.
- Animating an element whose class sets a CSS `transition` on the same property: remove the CSS one.
- `display:inline` elements cannot transform. Use `inline-block`.
- `layout` on a child inside a parent that resizes needs `layout` on the parent too.
- SSR hydration flash: `initial` renders in server HTML. If content must be visible without JS, do not start at `opacity:0`.
- Styled-components/Emotion wrappers: see `references/migration.md` (`isValidProp`).
- When a doc detail is missing here: fetch `https://motion.dev/docs/<page>.md`, or the hosted docs MCP `https://mcp.motion.dev`.

## References (load on demand)
- `references/animation-api.md`: transitions, variants, useAnimate, motion values, keyframes, presence hooks, router transitions.
- `references/layout.md`: layout, layoutId, groups, Reorder, troubleshooting.
- `references/scroll-gestures.md`: useScroll/useInView/useTransform/useSpring options, drag, gesture props.
- `references/migration.md`: framer-motion to motion, version notes, Next.js/bundler notes.
