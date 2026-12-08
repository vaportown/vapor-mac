# Source a model publisher icon

The on-device model list uses a bundled icon and a VoiceOver label to identify the publisher of each model on Mac and iPhone. The list is internal: Settings shows it under diagnostics only when the `VaporShowLocalModels` default is set (`defaults write town.vapor.mac VaporShowLocalModels -bool YES` on Mac). Run the offline check from the repository root.

```sh
python3 scripts/model-vendor-icons.py --check
```

1. Open the model card for the exact download revision. Follow its credits through conversions or quantizations to the publisher of that checkpoint. For example, Moondream released Parakeet Ultra and FluidInference converted it to Core ML.
2. Add the exact Settings model ID and a model-card link to the [publisher registry](../Sources/VaporUI/Resources/model-vendor-icons.json). Reuse the publisher entry across model sizes.
3. For a new publisher, look for its monochrome symbol in [Lobe Icons](https://github.com/lobehub/lobe-icons/tree/master/packages/static-svg/icons). Pin the raw SVG URL to a commit. If the collection lacks the mark, use an icon published on the vendor's own site and record that page as evidence. Preserve its colors with `"appearance": "original"` when internal detail depends on them.
4. Record the icon URL, filename, and SHA-256 of the reviewed bytes. Keep the copyright and license notices with the resources. When the publisher has no project mark, record its initials and the reason in the registry.
5. Run the sync and inspect the result beside a model name at 16 points. The sync verifies the pinned digest before writing artwork. A changed upstream file requires a new review and digest.

```sh
python3 scripts/model-vendor-icons.py --sync
python3 scripts/model-vendor-icons.py --check
```

Commit the registry, asset catalog, and applicable notices together. The repository check verifies every model, image digest, and image-set definition offline.
