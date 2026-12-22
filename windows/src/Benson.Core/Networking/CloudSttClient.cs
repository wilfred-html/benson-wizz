using System.Buffers.Binary;
using System.Runtime.InteropServices;
using Benson.Core.Audio;

namespace Benson.Core.Networking;

/// <summary>
/// Shared speech helpers: gain normalization, RIFF/WAVE packaging and wake-word cleanup of a transcript. Benson no
/// longer sends speech to OpenAI or Groq (speech recognition runs on this computer), so only these remain.
/// </summary>
public static class CloudSttClient
{
    private static readonly string[] LeadingFillers = ["hey", "okay", "ok", "yo", "hi", "hello", "uh", "um"];

    private static readonly string[] ElenaNearMisses = ["elena", "elenor", "eleanor", "elinor", "elener", "elenore"];
    private static readonly string[] BensonNearMisses = ["benson's", "bensons", "bentson", "bentsen", "benson", "bensen", "bensin"];
    private static readonly string[] JarvisNearMisses = ["jarvis's", "jarvis", "jarvas", "jarvus"];

    /// <summary>
    /// Percentile-based automatic gain normalization with soft clipping for quiet/relaxed 16-bit PCM voice clips
    /// (targets ~-18 dBFS active RMS, max +21.6 dB boost, ignores single-sample clicks/pops, never amplifies silence).
    /// </summary>
    public static short[] NormalizePcm16kForStt(short[] pcm16k) =>
        SttAudioHelpers.NormalizePcm16k(pcm16k);

    /// <summary>
    /// Converts 16-bit signed PCM samples to normalized <see langword="float"/> samples in <c>[-1.0, 1.0)</c>.
    /// </summary>
    public static float[] Pcm16ToNormalizedFloat(short[] pcm16k)
    {
        if (pcm16k is null || pcm16k.Length == 0)
            return [];

        const float scale = 1.0f / 32768.0f;
        var output = new float[pcm16k.Length];
        for (int i = 0; i < pcm16k.Length; i++)
            output[i] = pcm16k[i] * scale;
        return output;
    }

    /// <summary>
    /// Wraps mono 16-bit PCM samples into a little-endian RIFF/WAVE container.
    /// </summary>
    public static byte[] WrapPcm16kMonoInWav(ReadOnlySpan<short> pcm16k, int sampleRate = 16000)
    {
        const ushort channels = 1;
        const ushort bitsPerSample = 16;
        uint sr = (uint)Math.Max(1, sampleRate);
        ushort blockAlign = channels * (bitsPerSample / 8);
        uint byteRate = sr * blockAlign;

        long pcmByteCount = (long)pcm16k.Length * sizeof(short);
        int clampedBytes = (int)Math.Min(pcmByteCount, int.MaxValue - 44);
        uint dataSize = (uint)clampedBytes;
        uint riffSize = dataSize + 36;

        var wav = new byte[44 + clampedBytes];
        Span<byte> header = wav.AsSpan(0, 44);
        "RIFF"u8.CopyTo(header[0..4]);
        BinaryPrimitives.WriteUInt32LittleEndian(header[4..8], riffSize);
        "WAVE"u8.CopyTo(header[8..12]);
        "fmt "u8.CopyTo(header[12..16]);
        BinaryPrimitives.WriteUInt32LittleEndian(header[16..20], 16);
        BinaryPrimitives.WriteUInt16LittleEndian(header[20..22], 1); // PCM
        BinaryPrimitives.WriteUInt16LittleEndian(header[22..24], channels);
        BinaryPrimitives.WriteUInt32LittleEndian(header[24..28], sr);
        BinaryPrimitives.WriteUInt32LittleEndian(header[28..32], byteRate);
        BinaryPrimitives.WriteUInt16LittleEndian(header[32..34], blockAlign);
        BinaryPrimitives.WriteUInt16LittleEndian(header[34..36], bitsPerSample);
        "data"u8.CopyTo(header[36..40]);
        BinaryPrimitives.WriteUInt32LittleEndian(header[40..44], dataSize);

        if (clampedBytes > 0)
        {
            if (BitConverter.IsLittleEndian)
            {
                MemoryMarshal.AsBytes(pcm16k)[..clampedBytes].CopyTo(wav.AsSpan(44));
            }
            else
            {
                int sampleCount = clampedBytes / sizeof(short);
                Span<byte> dest = wav.AsSpan(44);
                for (int i = 0; i < sampleCount; i++)
                    BinaryPrimitives.WriteInt16LittleEndian(dest.Slice(i * 2, 2), pcm16k[i]);
            }
        }

        return wav;
    }

    /// <summary>
    /// Returns common fast-speech phonetic near-misses for the configured wake word.
    /// </summary>
    public static IReadOnlyList<string> PhoneticWakeNearMisses(string wakeWord)
    {
        string low = (wakeWord ?? string.Empty).Trim().ToLowerInvariant();
        if (low.Length == 0)
            return [];
        if (Array.IndexOf(ElenaNearMisses, low) >= 0)
            return ElenaNearMisses;
        if (Array.IndexOf(BensonNearMisses, low) >= 0)
            return BensonNearMisses;
        if (Array.IndexOf(JarvisNearMisses, low) >= 0)
            return JarvisNearMisses;
        return [low, $"{low}'s"];
    }

    /// <summary>
    /// Strips the configured wake word (with optional leading greeting filler or phonetic near-miss)
    /// and surrounding punctuation/whitespace from a transcript.
    /// </summary>
    public static string CleanCloudTranscript(string raw, string wakeWord)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return string.Empty;

        string output = raw.Trim();
        string wake = (wakeWord ?? string.Empty).Trim();
        if (wake.Length > 0)
        {
            if (TryStripWakeWord(output, wake, out string afterExact))
            {
                output = afterExact;
            }
            else
            {
                foreach (string variant in PhoneticWakeNearMisses(wake))
                {
                    if (variant.Equals(wake, StringComparison.OrdinalIgnoreCase))
                        continue;
                    if (TryStripLeadingWakeVariant(output, variant, out string afterVariant))
                    {
                        output = afterVariant;
                        break;
                    }
                }
            }
        }

        return TrimOuterWhitespaceAndCommas(output);
    }

    private static bool TryStripWakeWord(string text, string wake, out string remainder)
    {
        // Prefer stripping possessive forms before the bare wake word so "Benson's open..." doesn't leave "s open...".
        if (TryStripLeadingWakeVariant(text, wake + "'s", out remainder) ||
            TryStripLeadingWakeVariant(text, wake + "\u2019s", out remainder) ||
            TryStripLeadingWakeVariant(text, wake, out remainder))
        {
            return true;
        }

        // Otherwise strip a direct-address occurrence embedded after brief chatter ("... hey Benson, open Chrome"),
        // without wiping a command whose only mention is a non-address reference or trailing sign-off.
        var afterDirect = WakeWordMatcher.ExtractAfterWakeWord(text, wake, requireDirectAddress: true);
        if (afterDirect is not null &&
            (afterDirect.Length > 0 || text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length <= 2))
        {
            remainder = afterDirect;
            return true;
        }

        remainder = text;
        return false;
    }

    private static bool TryStripLeadingWakeVariant(string text, string variant, out string remainder)
    {
        int offset = SkipLeadingPunctuationAndWhitespace(text, 0);
        if (MatchesLeadingWord(text, offset, variant, out int afterVariant))
        {
            remainder = TrimLeadingPunctuationAndWhitespace(text[afterVariant..]);
            return true;
        }

        foreach (string filler in LeadingFillers)
        {
            if (MatchesLeadingWord(text, offset, filler, out int afterFiller))
            {
                int next = SkipLeadingPunctuationAndWhitespace(text, afterFiller);
                if (MatchesLeadingWord(text, next, variant, out int afterFillerWake))
                {
                    remainder = TrimLeadingPunctuationAndWhitespace(text[afterFillerWake..]);
                    return true;
                }
            }
        }

        remainder = text;
        return false;
    }

    private static bool MatchesLeadingWord(string text, int offset, string word, out int end)
    {
        if (offset + word.Length <= text.Length &&
            text.AsSpan(offset, word.Length).Equals(word.AsSpan(), StringComparison.OrdinalIgnoreCase))
        {
            int candidateEnd = offset + word.Length;
            if (candidateEnd == text.Length || !char.IsLetter(text[candidateEnd]))
            {
                end = candidateEnd;
                return true;
            }
        }

        end = offset;
        return false;
    }

    private static int SkipLeadingPunctuationAndWhitespace(string s, int index)
    {
        while (index < s.Length && (char.IsWhiteSpace(s[index]) || char.IsPunctuation(s[index])))
            index++;
        return index;
    }

    private static string TrimLeadingPunctuationAndWhitespace(string s)
    {
        int start = SkipLeadingPunctuationAndWhitespace(s, 0);
        return start >= s.Length ? string.Empty : s[start..];
    }

    private static string TrimOuterWhitespaceAndCommas(string s)
    {
        int start = 0;
        int end = s.Length - 1;
        while (start <= end && (char.IsWhiteSpace(s[start]) || s[start] == ','))
            start++;
        while (end >= start && (char.IsWhiteSpace(s[end]) || s[end] == ','))
            end--;
        return start > end ? string.Empty : s.Substring(start, end - start + 1);
    }
}
