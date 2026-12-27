/// Built-in transformation prompt presets for the JoyAI cloud engine.
///
/// JoyAI is a streaming video-to-video editor: it keeps the subject's motion,
/// pose and camera framing from the live camera and re-renders the person in
/// the appearance described by the prompt. Presets therefore describe *who
/// or what the streamer becomes* — a character, a public figure, a hero —
/// rendered photorealistically or in the named animation style, and must
/// not ask for new actions or camera moves.
///
/// [referenceAware] presets are meant to be combined with a reference image
/// (identity swap): they tell the model to carry the reference identity into
/// the transformed output instead of describing a face of its own.
/// Background handling is explicit: some presets forbid touching the
/// background, others deliberately replace it with a named room.
class PromptPreset {
  const PromptPreset(this.id, this.name, this.text,
      {this.referenceAware = false});

  final String id;
  final String name;
  final String text;

  /// True when the preset is written to pair with a reference image.
  final bool referenceAware;
}

const List<PromptPreset> kPromptPresets = [
  // --- Character transformations (no reference image needed) ---
  PromptPreset(
    'anime',
    'Anime character',
    'Render the person as the main character of a high-quality modern '
        'anime series: clean cel-shaded line work, crisp outlines, flat color '
        'fills with soft two-tone shading, detailed expressive eyes, vibrant '
        'saturated palette, gentle bloom on light sources. Preserve the '
        'person\'s hairstyle, clothing silhouette and every movement exactly '
        'as filmed; the live video becomes an anime version of the exact same '
        'person, not a different character. Keep the existing background and '
        'framing unchanged.',
  ),
  PromptPreset(
    'superhero',
    'Superhero',
    'Transform the person into a photorealistic live-action superhero: '
        'a fitted armored hero suit in deep navy and gold with subtle glowing '
        'circuit lines, a textured kevlar-weave surface, a short flowing cape, '
        'heroic upright posture, dramatic rim lighting that traces the suit '
        'armor. Render like a big-budget superhero film. Keep the person\'s '
        'face recognizable underneath the look, and keep head motion, '
        'expressions and body movement exactly as filmed. Do not alter the '
        'background, framing or scene.',
  ),
  PromptPreset(
    'secret-agent',
    'Secret agent',
    'Transform the person into a photorealistic secret agent: a sharp '
        'black tailored suit with a white shirt open at the collar, a discreet '
        'earpiece with a thin glowing line, a watch with a subtle metallic '
        'bezel, composed confident expression, cool cinematic key lighting '
        'with a faint blue tone. Render like a modern spy thriller. Keep the '
        'person\'s facial features recognizable, and keep head motion, '
        'expressions and body movement exactly as filmed. Do not alter the '
        'background, framing or scene.',
  ),
  PromptPreset(
    'samurai',
    'Samurai',
    'Transform the person into a photorealistic master samurai: layered '
        'dark lacquered armor over a deep indigo kimono, a katana resting at '
        'the hip, long hair tied back, stoic disciplined expression, moody '
        'side lighting with drifting dust in the air. Render like a period '
        'epic film. Keep the person\'s face recognizable, and keep head '
        'motion, expressions and body movement exactly as filmed. Do not '
        'alter the background, framing or scene.',
  ),
  PromptPreset(
    'astronaut',
    'Astronaut',
    'Transform the person into a photorealistic NASA astronaut: a white '
        'pressurized spacesuit with mission patches, red and blue stripes on '
        'the arms, a helmet held under one arm with the gold visor raised, '
        'clean clinical lighting with soft reflections on the suit panels. '
        'Render like real NASA mission footage. Keep the person\'s face '
        'recognizable through the open visor, and keep head motion, '
        'expressions and body movement exactly as filmed. Do not alter the '
        'background, framing or scene.',
  ),
  // --- Public-figure likeness (no reference image needed) ---
  PromptPreset(
    'look-trump',
    'Donald Trump',
    'Transform the person into a convincing likeness of Donald Trump: '
        'the distinctive long swept-back blonde comb-over hairstyle, tanned '
        'complexion, heavier facial structure with characteristic narrowed '
        'eyes and pursed expression, wearing a dark business suit with a '
        'white shirt and a long red tie. Render photorealistically with even '
        'flattering lighting. Keep the live subject\'s head motion, facial '
        'expressions, body language and all movement exactly as filmed; only '
        'the appearance becomes Donald Trump. Do not alter the background, '
        'framing or scene.',
  ),
  PromptPreset(
    'look-elon',
    'Elon Musk',
    'Transform the person into a convincing likeness of Elon Musk: short '
        'light-brown hair with a receding hairline, lean angular face, faint '
        'smirk, early-50s build, wearing a plain dark zip jacket or t-shirt. '
        'Render photorealistically with natural indoor lighting. Keep the '
        'live subject\'s head motion, facial expressions, body language and '
        'all movement exactly as filmed; only the appearance becomes Elon '
        'Musk. Do not alter the background, framing or scene.',
  ),
  PromptPreset(
    'look-action-star',
    'Action movie star',
    'Transform the person into a rugged Hollywood action-movie star: '
        'square jaw, short cropped dark hair, weathered confident expression, '
        'broad shoulders in a fitted black tactical shirt. Render with '
        'dramatic cinematic key lighting and a slight heroic low-angle feel. '
        'Keep the live subject\'s head motion, facial expressions, body '
        'language and all movement exactly as filmed; only the appearance '
        'changes. Do not alter the background, framing or scene.',
  ),
  // --- Reference-image (identity) presets ---
  PromptPreset(
    'ref-portrait',
    'Reference · identity swap (keep scene)',
    'Use the uploaded reference image as the identity source only: '
        'transfer the person\'s face, hairstyle and distinguishing features '
        'from the reference onto the live subject while keeping the live '
        'subject\'s body, pose, expression dynamics and all motion exactly as '
        'filmed. Do NOT change, replace, blur or remove the background, and do '
        'not restyle the scene: keep the existing room, objects, lighting and '
        'camera framing pixel-faithful to the captured video. The reference '
        'identity must stay consistent and stable in every frame; do not '
        'invent features that are not in the reference.',
    referenceAware: true,
  ),
  PromptPreset(
    'ref-bedroom',
    'Reference · bedroom background',
    'Use the uploaded reference image as the identity source: carry the '
        'person\'s face, hairstyle and distinguishing features from the '
        'reference onto the live subject, mapped onto the subject\'s pose and '
        'movement without distortion. Replace the background with a cozy, '
        'lived-in bedroom: an unmade bed with rumpled white and grey linens, '
        'a wooden nightstand with a warm glowing lamp, soft evening light from '
        'a side window, muted calm color palette. Keep the subject lit to '
        'match the new room so the composite looks natural. Identity stays '
        'consistent frame to frame; the reference defines who, the video '
        'defines motion.',
    referenceAware: true,
  ),
  PromptPreset(
    'ref-living-room',
    'Reference · sitting room background',
    'Use the uploaded reference image as the identity source: carry the '
        'person\'s face, hair and features from the reference while following '
        'the live subject\'s head motion, expressions and body movement '
        'exactly. Replace the background with a comfortable sitting room: a '
        'fabric couch with cushions, a low wooden coffee table, a patterned '
        'rug, a bookshelf and a floor lamp casting warm light, daylight '
        'coming from an off-screen window. Relight the subject to blend '
        'naturally into the room. Identity must remain consistent and '
        'recognizable in every frame; never drift away from the reference '
        'face.',
    referenceAware: true,
  ),
  PromptPreset(
    'ref-fantasy',
    'Reference · fantasy character',
    'Use the uploaded reference image as the identity source: carry the '
        'person\'s facial structure, eyes, hair and distinguishing features '
        'from the reference into the transformed output, mapped onto the live '
        'subject\'s pose and movement without distortion. Restyle the scene as '
        'a fantasy character: ornate detailed costume with metallic and fabric '
        'textures, magical ambient lighting with floating embers and soft '
        'glowing particles, ethereal rim light, painterly epic atmosphere, '
        'misty enchanted background. Keep identity stable frame to frame; the '
        'reference defines who, the video defines motion.',
    referenceAware: true,
  ),
  PromptPreset(
    'ref-sci-fi',
    'Reference · sci-fi crew',
    'Use the uploaded reference image as the identity source: preserve the '
        'person\'s face, hair and features from the reference while following '
        'the live subject\'s head motion, expressions and body movement '
        'exactly. Restyle the scene as a science-fiction starship bridge: '
        'sleek metallic paneling, cool blue and white console glow, holographic '
        'displays floating in the background, soft volumetric lighting, '
        'cinematic sci-fi color grade. Identity must remain consistent and '
        'recognizable in every frame; never drift away from the reference '
        'face.',
    referenceAware: true,
  ),
];

/// Style presets for the Instant Mirror engine (StreamDiffusionV2).
///
/// The mirror checkpoint ignores `ref_image` and restyles the whole
/// frame, so these are pure style/scene prompts: no identity wording,
/// no background-preservation phrasing and no reference-aware entries.
/// Verbatim from docs/mirror-integration.md §5.3.
const List<PromptPreset> kMirrorPromptPresets = [
  PromptPreset(
    'mirror-oil-painting',
    'Oil painting',
    'Turn the whole scene into a rich oil painting: expressive visible '
        'brushstrokes, thick impasto texture, warm golden palette, soft '
        'blended edges, classic fine-art portrait style.',
  ),
  PromptPreset(
    'mirror-anime',
    'Anime',
    'Transform the entire scene into vibrant 2D anime: clean cel-shaded '
        'colors, crisp ink outlines, expressive eyes, bright saturated '
        'palette, soft bloom, stylized anime background.',
  ),
  PromptPreset(
    'mirror-cyberpunk',
    'Cyberpunk',
    'Restyle the scene as cyberpunk neon noir: dark rain-slick streets, '
        'magenta and cyan neon glow, holographic signs, moody high contrast, '
        'cinematic sci-fi atmosphere.',
  ),
  PromptPreset(
    'mirror-watercolor',
    'Watercolor',
    'Render the entire image as a loose watercolor painting: soft '
        'translucent washes, delicate ink outlines, visible paper texture, '
        'pastel palette, gentle bleeding edges.',
  ),
  PromptPreset(
    'mirror-comic-book',
    'Comic book',
    'Transform the scene into a bold comic book panel: thick black ink '
        'outlines, halftone dot shading, saturated primary colors, dramatic '
        'graphic-novel style.',
  ),
  PromptPreset(
    'mirror-fantasy',
    'Fantasy',
    'Turn the scene into a high-fantasy world: ornate medieval clothing '
        'and armor, glowing magic particles, enchanted forest light, '
        'painterly cinematic atmosphere.',
  ),
  PromptPreset(
    'mirror-claymation',
    'Claymation',
    'Restyle everything as a handmade claymation stop-motion film: soft '
        'sculpted clay figures, fingerprints in the clay, tiny miniature set, '
        'warm studio lighting, playful handmade look.',
  ),
  PromptPreset(
    'mirror-retro-vhs',
    'Retro VHS',
    'Make the whole scene look like a 1980s VHS recording: soft '
        'scanlines, chromatic aberration, muted washed colors, analog video '
        'noise, nostalgic retro camcorder look.',
  ),
];

PromptPreset? promptPresetById(String id) {
  for (final preset in kPromptPresets) {
    if (preset.id == id) return preset;
  }
  return null;
}
