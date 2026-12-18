# Scroll, in-view and gestures detail

Sources: react-use-scroll, react-use-in-view, react-use-transform, react-drag, react-gestures, react-scroll-animations.

## useScroll
- Returns `scrollX, scrollY` (px), `scrollXProgress, scrollYProgress` (0..1), `scrollXLength, scrollYLength`.
- Options: `container` (ref of scrollable element; default window), `target` (element to track), `axis`, `offset`.
- `offset` is `[targetEdge containerEdge, ...]`. Common: `["start end","end start"]` (element enters bottom to leaves top), `["start end","center center"]` (enter until centered), `["start start","end start"]` (sticky hero fade).
- Where possible runs on native ScrollTimeline (hardware-accelerated). Reading `.get()` forces the JS path; keep values flowing through `style`/`useTransform`.
- Progress bar: `<motion.div style={{scaleX:scrollYProgress, transformOrigin:"0%"}}/>` fixed to top.
- Parallax: `const y=useTransform(scrollYProgress,[0,1],["-15%","15%"])` on an oversized child inside an `overflow:hidden` wrapper.
- Target must have a non-static layout box; hidden or `display:none` targets report no progress.
- `container` and `target` refs must be attached on first render (not conditionally mounted); a static-positioned container can trigger a Motion warning, so give it a non-static `position`.

## useInView and whileInView
- `useInView(ref,{once, amount:"some"|"all"|0..1, margin:"0px -20px", root})`. State-based, re-renders on change.
- `whileInView` + `viewport={{once:true, amount:0.3, margin:"0px 0px -100px 0px"}}` is cheaper (no React state); `onViewportEnter/Leave` callbacks.
- Use `once:true` for reveals. Re-triggering reveals every scroll is noisy and a reduced-motion hazard.

## useTransform and useSpring
- Range map: `useTransform(v,[in...],[out...],{clamp:false, ease})`; outputs may be numbers, colors or strings with matching shapes.
- Function: `useTransform(()=>a.get()+b.get())`; `useTransform(v, latest => latest*2)`.
- `useSpring(source,{stiffness,damping,mass,restDelta})` follows a motion value or number; `useSpring(0)` standalone, then `.set()`.

## Gestures
- Props: `whileHover`, `whileTap`, `whileFocus` (keyboard focus-visible semantics), `whileDrag`, `whileInView`; callbacks `onHoverStart/End`, `onTap`, `onTapStart`, `onTapCancel`, `onFocus`, `onPan*`, `onDrag*`.
- Hover only fires for real pointers (not emulated by touch). Tap fires for pointer and keyboard (Enter) on focusable elements.
- Drag: `drag`, `dragConstraints`, `dragElastic` (0..1), `dragMomentum`, `dragSnapToOrigin`, `dragDirectionLock`, `dragPropagation`, `dragListener={false}` + `useDragControls().start(e)` for handles, `dragTransition={{bounceStiffness,bounceDamping,power,timeConstant}}`.
- `dragConstraints` as a ref: the parent must have a measurable size.
- Swipe dismiss: in `onDragEnd(_, info)` compare `info.offset.x` and `info.velocity.x` to thresholds, then update state; do not hand-roll pointer listeners.
- Set `touch-action: none` (or `pan-y` for horizontal-drag in a vertical page) on draggables.
- Accessibility: drag is not keyboard operable. Offer buttons or arrow keys with equivalent behavior.

## Vanilla JS equivalents
- `scroll(animate(el,{opacity:[0,1]}))`, `scroll(progress=>..., {target, offset})`, `inView(el, cb, {amount})` from `"motion"`.
