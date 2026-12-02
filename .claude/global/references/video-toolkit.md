# Daily Videos toolkit reference

## Start a video

1. From `/home/masha/projects/daily-videos`, run `/home/masha/projects/daily-videos/scripts/new-video.sh my-video "One-line goal" /general-video production`.
2. Read `/home/masha/projects/daily-videos/videos/CLAUDE.md` and the new folder's intent block. Keep one video per folder.
3. Install the pinned dependencies once with `npm ci --prefix /home/masha/projects/daily-videos/toolkit`.
4. For music-led work, build an audio map and check word times before writing the treatment or storyboard.
5. Choose a style and try `/home/masha/projects/daily-videos/toolkit/export-style.sh <style> <new-draft-folder>`. Copy the needed scene code and assets into the provisioned video. Pick the theme, storyboard the scenes, and write their handoff table.
6. Use local tools and models for production, and keep generated media and render outputs out of version control.

## Paths

- Toolkit setup and theme in `/home/masha/projects/daily-videos/toolkit/README.md` and `/home/masha/projects/daily-videos/toolkit/theme.js`.
- Audio map in `/home/masha/projects/daily-videos/toolkit/audiomap/README.md`.
- Shader generator and scene library in `/home/masha/projects/daily-videos/toolkit/chorusgl/README.md` and `/home/masha/projects/daily-videos/toolkit/plate/README.md`.
- Timing helpers in `/home/masha/projects/daily-videos/toolkit/timing/README.md`.
- Snapshots in `/home/masha/projects/daily-videos/toolkit/snapshot/README.md`.
- The 37 visual styles in `/home/masha/projects/daily-videos/styles/CATALOG.md`.
- Full production method in `/home/masha/projects/daily-videos/docs/BEST_PRACTICES.md`.

## Ten rules

1. Use original music and approved facts. Pick the recording before designing the edit.
2. Map beats, bars, changes and word timings before building visual scenes.
3. Cut lyric-led sections on the next first sung word. Check pickups and number timing by ear.
4. Have every worker read the same treatment, palette, font roles, motif and source list.
5. Give every scene one clear focal point and the audience something concrete to watch.
6. Let a visible action cause each style change. Record and match both pictures at every boundary.
7. Use scene-local time, scoped ids, local assets, seeded randomness and a paused seekable timeline.
8. Keep words legible, in sung order, and clear of effects. Land counters on the spoken number.
9. Critique the plan and the assembled edit. Inspect contact sheets and both sides of cuts.
10. Budget draft and final renders, verify duration and playback, and keep outputs out of git.
