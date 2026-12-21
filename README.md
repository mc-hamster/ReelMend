# ReelMend open film gallery

Serve the contents of this folder together on a static host. The entry point is `index.html`. Use the standalone HTML supplied separately for offline review. No server-side code, packages, fonts or API keys are required.

Keep the relative `assets/` and `rights/` paths. Serve MP4 files as video/mp4 and WebP files as image/webp. The site loads one short comparison stream per scene. The page uses inline CSS and JavaScript, local media and blob URLs for frame seeking. If you set a Content Security Policy, permit those features.

Each video contains three stacked tracks in a single image for reliable synchronization. The page displays them in parallel or as a wipe. The WebP files are fallback comparison posters. The JPEGs are scene selectors.

## Credits

See [the source register](rights/Sources.html) and [provenance manifest](rights/provenance.json). Retain all source credits, the link to CC BY 3.0 and the description of all changes. The videos and stills are adapted excerpts under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). No endorsement is implied.

- Tears of Steel — (CC) Blender Foundation | mango.blender.org ([terms](https://mango.blender.org/sharing/))
- Sintel — © copyright Blender Foundation | durian.blender.org ([terms](https://durian.blender.org/sharing/))
- Big Buck Bunny — (c) copyright 2008, Blender Foundation / www.bigbuckbunny.org ([terms](https://peach.blender.org/about/))

The unminified viewer code in index.html is © 2026 ReelMend contributors under [GNU GPL version 3 only](LICENSE). It comes without warranty.
