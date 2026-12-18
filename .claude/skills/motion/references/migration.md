# Migration and version notes

Sources: https://motion.dev/docs/react-upgrade-guide, react-installation.

## framer-motion to motion
- Same library, renamed. API unchanged.
- Steps:
  1. `npm i motion` (pin to current minor).
  2. Replace imports: `from "framer-motion"` to `from "motion/react"`. LazyMotion `m`: `import * as m from "framer-motion/m"` becomes `import * as m from "motion/react-m"`. Next server files: `"motion/react-client"`.
  3. `npm rm framer-motion` (and `framer-motion-3d` if present, after checking it still has users).
  4. Search: `grep -rn "framer-motion" --include=*.{ts,tsx,js,jsx,mjs} --exclude-dir=node_modules .`; also check `package.json`, bundler aliases, jest `transformIgnorePatterns`, `next.config` `transpilePackages`, `optimizePackageImports`, and mocks (`jest.mock("framer-motion")`).
  5. Typecheck, run tests, run a browser check.
- Project with BOTH installed: finish the swap in one commit. Libraries that depend on framer-motion (UI kits) may keep a transitive copy; context does not cross copies, so wrap such components' subtree in their own `MotionConfig` if reduced motion must apply, or prefer versions that import from `motion`.
- Codemod-by-sed is safe for the import specifier only. Do not rename identifiers.

## Version notes (check the project's installed version)
- 15.0: SVG values written as inline styles (stylesheet `fill` rules no longer override animated values; read with `getComputedStyle`). `pathSpacing` default is `1 - pathLength` (set `pathSpacing:1` for old behavior). `motion` loads layout/drag code lazily (tests: `await preloadFeatures()`; single-file bundles: import from `motion/react-sync`). Exiting children get `inert`.
- 14.0: no breaking changes.
- 13.0: `@emotion/is-prop-valid` no longer auto-used. If styled-components/Emotion-wrapped motion components leak props to the DOM: `<MotionConfig isValidProp={isPropValid}>` with `import isPropValid from "@emotion/is-prop-valid"`.
- Automatic upgrade: Motion AI Kit (`npx motion-ai`, `/motion upgrade`). Free docs-search MCP: `https://mcp.motion.dev`. Review third-party tooling before installing.

## Install notes
- CDN: `https://cdn.jsdelivr.net/npm/motion@<fixed-version>/react/+esm`. Pin a version.
- Next.js Pages Router needs no directive; App Router needs `"use client"` or `motion/react-client`.
- Vite/Webpack: nothing special. ESM and CJS builds exist (Jest defaults to CJS, which includes layout/drag code).
- Motion+ (paid: Cursor, Ticker, AnimateNumber, etc.) is a separate private registry; do not add it unless the project already has a licence.
