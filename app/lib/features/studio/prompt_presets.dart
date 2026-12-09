/// Built-in transformation prompt presets for the JoyAI cloud engine.
///
/// JoyAI is a streaming video-to-video editor: it keeps the subject's motion,
/// pose and camera framing from the live camera and re-renders the scene in
/// the style described by the prompt. Prompts therefore describe the *target
/// look* (style, lighting, materials, palette) and must not ask for new
/// actions or camera moves.
///
/// [referenceAware] presets are meant to be combined with a reference image
/// (identity swap): they tell the model to carry the reference identity into
/// the styled output instead of describing a face of its own.
class PromptPreset {
  const PromptPreset(this.id, this.name, this.text, {this.referenceAware = false});

  final String id;
  final String name;
  final String text;

  /// True when the preset is written to pair with a reference image.
  final bool referenceAware;
}

const List<PromptPreset> kPromptPresets = [
  PromptPreset(
    'cinematic',
    'Cinematic film',
    'Transform the scene into a cinematic film still: shallow depth of '
    'field with a soft bokeh background, anamorphic lens character, warm '
    'key light from the left with cool rim light separating the subject '
    'from the background, subtle film grain, teal-and-orange color grade, '
    'high dynamic range with protected highlights and rich shadows. Keep '
    'the person\'s identity, facial features, expression and all motion '
    'exactly as captured; restyle lighting, background and color only.',
  ),
  PromptPreset(
    'anime',
    'Anime',
    'Render the scene as a high-quality modern anime animation frame: clean '
    'cel-shaded line work with crisp outlines, flat color fills with soft '
    'two-tone shading, detailed expressive eyes, vibrant saturated palette, '
    'painted backgrounds with soft atmospheric depth, gentle bloom on light '
    'sources. Preserve the subject\'s face proportions, hairstyle, clothing '
    'silhouette and every movement exactly as filmed; translate the live '
    'video into anime style without changing poses or framing.',
  ),
  PromptPreset(
    'cyberpunk',
    'Cyberpunk neon',
    'Restyle the scene as a cyberpunk night cityscape: neon signage in '
    'magenta, cyan and electric purple reflecting on wet surfaces, dense '
    'holographic advertisements in the background, atmospheric haze and '
    'light rain, dark moody ambient lighting with strong colored rim light '
    'on the subject, futuristic urban textures. Keep the person\'s face, '
    'body shape, clothing and all motion unchanged; only the environment, '
    'lighting and color treatment become cyberpunk.',
  ),
  PromptPreset(
    'oil-painting',
    'Oil painting',
    'Transform the scene into a classical oil painting: visible thick '
    'impasto brush strokes, canvas texture, rich layered pigments, '
    'warm Renaissance-style chiaroscuro lighting with a single soft light '
    'source, muted earthy palette with deep shadows, soft edges where forms '
    'meet. Preserve the subject\'s identity, proportions and all movement '
    'precisely; the output should look like a living oil portrait of the '
    'exact scene being filmed.',
  ),
  PromptPreset(
    '3d-render',
    '3D render',
    'Render the scene as a polished 3D animated film frame: smooth '
    'stylized character surfaces with subsurface scattering, soft global '
    'illumination, physically-based materials, gentle ambient occlusion, '
    'clean studio-style three-point lighting, slightly oversized expressive '
    'eyes and simplified geometric shapes. Keep the person\'s likeness, '
    'hairstyle, outfit and all motion exactly as captured while converting '
    'the whole scene into a stylized 3D render.',
  ),
  PromptPreset(
    'watercolor',
    'Watercolor',
    'Transform the scene into a watercolor painting on textured paper: soft '
    'wet-on-wet color bleeding at the edges, translucent layered washes, '
    'visible paper grain, loose confident brushwork with minimal fine '
    'detail, gentle pastel palette with occasional saturated accents, white '
    'paper showing through the lightest areas. Preserve the subject\'s '
    'identity, pose continuity and every movement; the video should look '
    'like a watercolor painting being painted in real time.',
  ),
  PromptPreset(
    'noir',
    'Film noir',
    'Restyle the scene as black-and-white film noir: high-contrast '
    'monochrome grading with deep blacks and bright specular highlights, '
    'hard directional lighting casting sharp geometric shadows, dramatic '
    'venetian-blind shadow patterns on background surfaces, subtle film '
    'grain and slight halation around light sources, 1940s cinematography '
    'feel. Keep the subject\'s facial structure, expression and all motion '
    'exactly as filmed; convert color to noir monochrome and reshape the '
    'lighting only.',
  ),
  PromptPreset(
    'golden-hour',
    'Golden hour',
    'Re-light the scene for golden hour: low warm sunlight entering from a '
    'side angle, long soft shadows, amber and peach tones across the whole '
    'frame, gentle lens flare when the subject turns toward the light, '
    'atmospheric haze near the horizon, softly glowing highlights on skin '
    'and hair. Keep the person\'s identity, clothing and all motion '
    'unchanged; only the lighting, color temperature and atmosphere shift '
    'to golden hour.',
  ),
  // --- Reference-image (identity) presets ---
  PromptPreset(
    'ref-portrait',
    'Reference · studio portrait',
    'Use the uploaded reference image as the identity source: transfer the '
    'person\'s face, hairstyle and distinguishing features from the '
    'reference onto the live subject while keeping the live subject\'s '
    'body, pose, expression dynamics and all motion exactly as filmed. '
    'Restyle the scene as a clean studio portrait: seamless neutral gray '
    'background, soft beauty-dish key light with a fill card, crisp focus '
    'on the eyes, natural skin tones, professional headshot lighting. The '
    'reference identity must stay consistent and stable in every frame; '
    'do not invent features that are not in the reference.',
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

PromptPreset? promptPresetById(String id) {
  for (final preset in kPromptPresets) {
    if (preset.id == id) return preset;
  }
  return null;
}