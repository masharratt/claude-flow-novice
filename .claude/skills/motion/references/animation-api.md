# Animation API detail

Source: https://motion.dev/docs/react-animation, react-transitions, react-animate-presence, react-use-animate (append `.md` for raw text).

## Transitions
- Shape: `{duration, delay, ease, type, repeat, repeatType, repeatDelay}`. `ease`: `"linear" | "easeIn" | "easeOut" | "easeInOut" | "circOut" | "backOut" | [x1,y1,x2,y2]`.
- Keyframes: `animate={{ x:[0,100,0] }} transition={{ times:[0,0.4,1], duration:1 }}`. `null` as first keyframe keeps current value.
- Loop: `transition={{ repeat:Infinity, repeatType:"reverse", duration:1 }}`. Loops must stop or be gated under reduced motion.
- Per-state: put `transition` inside the target (`whileHover={{ scale:1.05, transition:{duration:0.1} }}`).
- Spring: `{type:"spring", visualDuration, bounce}` or `{stiffness, damping, mass}`. `duration`+`bounce` is a fixed-length spring and ignores incoming velocity; `visualDuration` keeps velocity.
- `inertia` type is for drag release (`dragTransition`).

## Variants
- Object of named targets. `transition` inside a variant applies to that state.
- Orchestration keys (inside the parent's target transition): `delayChildren`, `staggerChildren` (number) or `delayChildren: stagger(0.1,{from:"last"|"center"|index})`, `when:"beforeChildren"|"afterChildren"`.
- Grid stagger: `stagger(0.05,{grid:[cols,rows],from:"center"})`.
- A variant label on a parent flows to every descendant `motion` element that declares `variants`. A child that sets `animate` itself breaks inheritance.
- Dynamic: `variants={{ show:(i)=>({opacity:1,transition:{delay:i*0.05}}) }}` with `custom={i}`.
- Controlling from outside: `animate={isOpen ? "open" : "closed"}`.

## Motion values
- `const x = useMotionValue(0)`; `style={{x}}`; `x.get()/set()`; `x.on("change", fn)` (clean up the returned unsubscribe in an effect).
- `useTransform(x,[0,100],[1,0])`, `useTransform(()=>x.get()*2)` (function form tracks dependencies), `useSpring(x,{stiffness:300,damping:30})`, `useVelocity`, `useMotionTemplate`.
- Writing a motion value never re-renders React; reading `.get()` during render does not subscribe.

## useAnimate (imperative)
- `const [scope, animate] = useAnimate()`; attach `ref={scope}`; `await animate(".item",{opacity:1},{delay:stagger(0.1)})`. Selectors are scoped to `scope`.
- Sequences: `animate([["#a",{x:100}],["#b",{y:50},{at:"<"}]])`.
- Controls: `const c = animate(...)`; `c.pause() / play() / stop() / cancel() / complete() / time / speed`. Stops on unmount automatically.
- Mini (`motion/mini`) is WAAPI-only, ~3kb; no independent transforms, sequences or motion values.

## AnimatePresence extras
- Props: `mode` (`sync` default | `wait` | `popLayout`), `initial={false}` (children skip enter on first render), `custom`, `onExitComplete`, `propagate` (nested presence runs children exits when parent leaves).
- `wait` supports one child. `popLayout` needs `forwardRef` on custom children and a non-static positioned parent for correct popping.
- `usePresence()` returns `[isPresent, safeToRemove]`; call `safeToRemove()` after custom cleanup. `useIsPresent()` for read-only.
- Keys: lists use stable ids, never array index when items reorder or delete.
- Exit never plays if the parent unmounts the whole AnimatePresence. Keep it mounted.

## Router page transitions
- Next.js App Router: layouts persist across navigation, so exit animations on page components do not run. Use a client template (`template.tsx`) for enter-only animation, or a client wrapper that freezes the old route's `LayoutRouterContext` (fragile, undocumented). Default to enter-only unless asked.
- React Router / TanStack Router: `<AnimatePresence mode="wait"><motion.div key={location.pathname} ...>` around the `Outlet`/`useRoutes` result with `location` passed explicitly.
- Browser-native alternative: `AnimateView` (React 19.3+) or the View Transitions API.

## Non-DOM
- SVG: `motion.path` with `pathLength`, `pathOffset`, `pathSpacing` (Motion 15 default `pathSpacing = 1 - pathLength`).
- 3D: not covered by the DOM `motion` components; animate Three.js objects with `animate()` and motion values.
- Custom component: `motion.create(Component)`; it must forward `ref` to a DOM node. Define it outside render.
