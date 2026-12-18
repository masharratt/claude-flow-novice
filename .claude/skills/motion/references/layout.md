# Layout animation detail

Source: https://motion.dev/docs/react-layout-animations

## Props
- `layout`: animate size and position. `layout="position"` position only; `layout="size"` size only.
- `layoutId`: shared element. When one with the same id mounts as another unmounts, Motion animates between them. Shared ids need to be unique within a `LayoutGroup id` namespace.
- `layoutDependency`: re-measure only when this value changes (perf for layout-heavy components that rerender often).
- `layoutScroll`: scrollable ancestor. `layoutRoot`: fixed-position ancestor.
- `onLayoutAnimationStart/Complete`, `transition={{layout:{type:"spring",bounce:0.2}}}`.

## Patterns
- Tabs underline: render `<motion.div layoutId="underline"/>` only inside the active tab.
- Card to modal: same `layoutId` on card and modal root, modal inside `AnimatePresence`; content inside the modal fades separately.
- Accordion / expand: toggle content, add `layout` to the container and siblings (siblings via `LayoutGroup`).
- Filtered/reordered grid: `layout` on items, `AnimatePresence mode="popLayout"` + `exit`.
- Drag to reorder: `Reorder.Group axis="y" values={items} onReorder={setItems}` with `Reorder.Item value={item} key={item.id}`. Needs `domMax` under LazyMotion.

## Troubleshooting
- Squashed or stretched children: add `layout` to the child too, or use `layout="position"`.
- Distorted radius or shadow: set them in `style`, not CSS classes.
- Wrong start position inside scrolled container: `layoutScroll`.
- Jump inside `position:fixed`: `layoutRoot`.
- Nothing animates: the change must come from a React render (class toggle by direct DOM does not count) and the element must stay mounted (or use `layoutId` / `AnimatePresence`).
- Siblings snap: wrap in `LayoutGroup`, or put `layout` on them.
- Text/images warp mid-animation: `layout="position"`.
- `display:inline` elements: use `inline-block`.
- Motion 15: layout code loads on demand; tests need `await preloadFeatures()`.
- Native View Transitions differ: they snapshot pixels and cannot be interrupted smoothly; Motion layout animates real elements with springs and is interruptible.
