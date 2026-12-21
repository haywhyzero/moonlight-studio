/// Curated metadata for Beatrice model-pack voices whose identity is known.
///
/// The voice list itself always comes from the pack's TOML; this only adds a
/// human label (gender, tuning hints) for the voices the official packs and
/// the well-known community packs ship, so the UI can suggest sensible pitch
/// settings when a voice is picked. Unknown voices simply get no curation.
class BeatriceVoiceCuration {
  /// `'female'` or `'male'`, matched against the voice name.
  final String gender;

  /// Formant shift (semitones) recommended for this voice.
  final double recommendedFormantShift;

  /// Pitch offset (semitones) recommended for this voice.
  final double recommendedPitchOffset;

  /// Short tuning note shown under the voice selector.
  final String note;

  const BeatriceVoiceCuration({
    required this.gender,
    this.recommendedFormantShift = 0.0,
    this.recommendedPitchOffset = 0.0,
    this.note = '',
  });
}

class BeatriceVoiceCatalog {
  static const List<_KnownVoice> _known = [
    // Official Beatrice 2 model pack 1 (beatrice_2.0.0-rc.0 official_model_1).
    _KnownVoice(
      match: 'つくよみちゃん',
      curation: BeatriceVoiceCuration(
        gender: 'female',
        note: 'Bright female character voice; keep "Your average pitch" '
            'accurate and start with formant 0.',
      ),
    ),
    _KnownVoice(
      match: 'コパス',
      curation: BeatriceVoiceCuration(
        gender: 'female',
        note: 'Soft female character voice.',
      ),
    ),
    _KnownVoice(
      match: '刻鳴時雨',
      curation: BeatriceVoiceCuration(
        gender: 'female',
        note: 'Female character voice.',
      ),
    ),
    _KnownVoice(
      match: 'しぐれ',
      curation: BeatriceVoiceCuration(
        gender: 'female',
        note: 'Female character voice.',
      ),
    ),
    _KnownVoice(
      match: 'olune',
      curation: BeatriceVoiceCuration(
        gender: 'male',
        note: 'Male, English-oriented character voice.',
      ),
    ),
 // beatrice_paraphernalia_jvs (inside the official VST3 zip): 100 voices
 // from the JVS corpus, a mixed-gender Japanese voice library. The TOML
 // carries no gender tag, so the label stays neutral; higher
 // average_pitch means a higher voice.
 _KnownVoice(
 match: 'jvs',
 curation: BeatriceVoiceCuration(
 gender: 'unknown',
 note: 'JVS corpus voice (male and female speakers mixed; the pack does not'
 'say which. Higher average_pitch means a higher voice.',
 ),
 ),
  ];

  /// Curation for a voice by name, or `null` when the voice is unknown.
  static BeatriceVoiceCuration? forVoice(String name) {
    final normalized = name.toLowerCase().replaceAll(' ', '');
    if (normalized.isEmpty) return null;
    for (final known in _known) {
      if (normalized.contains(known.match)) return known.curation;
    }
    return null;
  }
}

class _KnownVoice {
  final String match;
  final BeatriceVoiceCuration curation;

  const _KnownVoice({required this.match, required this.curation});
}
