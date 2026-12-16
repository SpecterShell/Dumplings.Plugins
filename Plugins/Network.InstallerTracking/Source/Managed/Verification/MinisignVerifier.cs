// SPDX-License-Identifier: Apache-2.0
using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using Org.BouncyCastle.Crypto.Digests;
using Org.BouncyCastle.Math.EC.Rfc8032;

namespace Dumplings.Verification
{
    public sealed class MinisignVerificationResult
    {
        public string KeyIdHex { get; init; } = string.Empty;
        public string Algorithm { get; init; } = string.Empty;
        public string UntrustedComment { get; init; } = string.Empty;
        public string TrustedComment { get; init; } = string.Empty;
    }

    public static class MinisignVerifier
    {
        private const long MaxLegacyEdBytes = 256L * 1024L * 1024L;
        private static readonly byte[] UntrustedPrefix = Encoding.ASCII.GetBytes("untrusted comment: ");
        private static readonly byte[] TrustedPrefix = Encoding.ASCII.GetBytes("trusted comment: ");

        public static string GetBouncyCastleAssemblyLocation() => typeof(Ed25519).Assembly.Location;

        public static MinisignVerificationResult VerifyFile(string filePath, byte[] publicKeyRawBytes, byte[] signatureRawBytes, bool allowLegacyEd)
        {
            if (string.IsNullOrWhiteSpace(filePath))
                throw new ArgumentException("Target file path is required.", nameof(filePath));
            if (publicKeyRawBytes == null || publicKeyRawBytes.Length == 0)
                throw new ArgumentException("Pinned Minisign public key is required.", nameof(publicKeyRawBytes));
            if (signatureRawBytes == null || signatureRawBytes.Length == 0)
                throw new ArgumentException("Minisign signature is required.", nameof(signatureRawBytes));

            byte[] pubBinary = ParsePublicKeyDocument(publicKeyRawBytes);
            if (pubBinary.Length != 42)
                throw new CryptographicException($"Invalid Minisign public key length ({pubBinary.Length} bytes; expected 42).");
            if (pubBinary[0] != (byte)'E' || pubBinary[1] != (byte)'d')
                throw new CryptographicException("Invalid Minisign public key algorithm header (expected 'Ed').");

            byte[] pubKeyId = new byte[8];
            byte[] pubKey = new byte[32];
            Buffer.BlockCopy(pubBinary, 2, pubKeyId, 0, 8);
            Buffer.BlockCopy(pubBinary, 10, pubKey, 0, 32);

            if (!Ed25519.ValidatePublicKeyFull(pubKey, 0))
                throw new CryptographicException("Pinned Minisign Ed25519 public key is invalid or small-order.");

            ParsedMinisig sig = ParseSignatureDocument(signatureRawBytes);
            bool isPrehashed;
            string algoName;
            if (sig.SigAlgo0 == (byte)'E' && sig.SigAlgo1 == (byte)'D')
            {
                isPrehashed = true;
                algoName = "ED";
            }
            else if (sig.SigAlgo0 == (byte)'E' && sig.SigAlgo1 == (byte)'d')
            {
                if (!allowLegacyEd)
                    throw new CryptographicException("Legacy non-prehashed Minisign 'Ed' signatures are disabled by default; set AllowLegacyEd to enable.");
                isPrehashed = false;
                algoName = "Ed";
            }
            else
            {
                throw new CryptographicException("Unsupported Minisign signature algorithm identifier.");
            }

            if (!CryptographicOperations.FixedTimeEquals(pubKeyId, sig.KeyId))
                throw new CryptographicException($"Minisign signature key ID '{Convert.ToHexString(sig.KeyId)}' does not match pinned key ID '{Convert.ToHexString(pubKeyId)}'.");

            byte[] payloadMessage;
            if (isPrehashed)
            {
                payloadMessage = ComputeBlake2b512(filePath);
            }
            else
            {
                var info = new FileInfo(filePath);
                if (!info.Exists)
                    throw new FileNotFoundException("Target file not found.", filePath);
                if (info.Length > MaxLegacyEdBytes)
                    throw new CryptographicException($"Target file exceeds the {MaxLegacyEdBytes}-byte limit for legacy non-prehashed Minisign 'Ed' verification.");
                payloadMessage = File.ReadAllBytes(filePath);
            }

            if (!Ed25519.Verify(sig.FileSignature, 0, pubKey, 0, payloadMessage, 0, payloadMessage.Length))
                throw new CryptographicException("Minisign payload Ed25519 signature verification failed.");

            byte[] globalMessage = new byte[64 + sig.TrustedCommentBytes.Length];
            Buffer.BlockCopy(sig.FileSignature, 0, globalMessage, 0, 64);
            Buffer.BlockCopy(sig.TrustedCommentBytes, 0, globalMessage, 64, sig.TrustedCommentBytes.Length);

            if (!Ed25519.Verify(sig.GlobalSignature, 0, pubKey, 0, globalMessage, 0, globalMessage.Length))
                throw new CryptographicException("Minisign trusted-comment global Ed25519 signature verification failed.");

            return new MinisignVerificationResult
            {
                KeyIdHex = Convert.ToHexString(pubKeyId),
                Algorithm = algoName,
                UntrustedComment = Encoding.UTF8.GetString(sig.UntrustedCommentBytes),
                TrustedComment = Encoding.UTF8.GetString(sig.TrustedCommentBytes)
            };
        }

        private static byte[] ComputeBlake2b512(string filePath)
        {
            var digest = new Blake2bDigest(512);
            using var stream = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read, 1024 * 128, FileOptions.SequentialScan);
            byte[] buffer = new byte[1024 * 128];
            int read;
            while ((read = stream.Read(buffer, 0, buffer.Length)) > 0)
            {
                digest.BlockUpdate(buffer, 0, read);
            }
            byte[] output = new byte[digest.GetDigestSize()];
            digest.DoFinal(output, 0);
            return output;
        }

        private static byte[] ParsePublicKeyDocument(byte[] rawBytes)
        {
            byte[] normalized = StripUtf8Bom(rawBytes);
            byte[][] lines = SplitNonEmptyTrailingNewlines(normalized);
            if (lines.Length == 1)
            {
                byte[] decoded = DecodeStrictBase64Bytes(lines[0], "Minisign public key");
                if (decoded.Length == 42 && decoded[0] == (byte)'E' && decoded[1] == (byte)'d')
                    return decoded;

                // Tauri updater base64-encodes the entire 2-line Minisign .pub document.
                byte[][] innerLines = SplitNonEmptyTrailingNewlines(StripUtf8Bom(decoded));
                if (innerLines.Length == 2 && StartsWith(innerLines[0], UntrustedPrefix))
                    return DecodeStrictBase64Bytes(innerLines[1], "Tauri Minisign public key");

                throw new CryptographicException("Minisign public key is neither a 42-byte raw key nor a Tauri base64-encoded .pub document.");
            }

            if (lines.Length == 2 && StartsWith(lines[0], UntrustedPrefix))
            {
                return DecodeStrictBase64Bytes(lines[1], "Minisign public key");
            }

            throw new CryptographicException("Invalid Minisign public key document format (expected 1-line key, 2-line .pub, or Tauri base64 .pub).");
        }

        private sealed class ParsedMinisig
        {
            public byte SigAlgo0 { get; init; }
            public byte SigAlgo1 { get; init; }
            public byte[] KeyId { get; init; } = Array.Empty<byte>();
            public byte[] FileSignature { get; init; } = Array.Empty<byte>();
            public byte[] UntrustedCommentBytes { get; init; } = Array.Empty<byte>();
            public byte[] TrustedCommentBytes { get; init; } = Array.Empty<byte>();
            public byte[] GlobalSignature { get; init; } = Array.Empty<byte>();
        }

        private static ParsedMinisig ParseSignatureDocument(byte[] rawBytes)
        {
            byte[] normalized = StripUtf8Bom(rawBytes);
            byte[][] lines = SplitNonEmptyTrailingNewlines(normalized);

            // Tauri updater base64-encodes the entire 4-line Minisign signature document.
            if (lines.Length == 1)
            {
                byte[] decoded = DecodeStrictBase64Bytes(lines[0], "Tauri Minisign signature");
                lines = SplitNonEmptyTrailingNewlines(StripUtf8Bom(decoded));
            }

            if (lines.Length != 4)
                throw new CryptographicException($"Invalid Minisign signature format (expected 4 lines, got {lines.Length}).");

            if (!StartsWith(lines[0], UntrustedPrefix))
                throw new CryptographicException("Minisign signature line 1 must start with 'untrusted comment: '.");
            if (!StartsWith(lines[2], TrustedPrefix))
                throw new CryptographicException("Minisign signature line 3 must start with 'trusted comment: '.");

            byte[] sigBinary = DecodeStrictBase64Bytes(lines[1], "Minisign signature block");
            if (sigBinary.Length != 74)
                throw new CryptographicException($"Invalid Minisign signature block length ({sigBinary.Length} bytes; expected 74).");

            byte[] globalSig = DecodeStrictBase64Bytes(lines[3], "Minisign global signature");
            if (globalSig.Length != 64)
                throw new CryptographicException($"Invalid Minisign global signature length ({globalSig.Length} bytes; expected 64).");

            byte[] keyId = new byte[8];
            byte[] fileSig = new byte[64];
            Buffer.BlockCopy(sigBinary, 2, keyId, 0, 8);
            Buffer.BlockCopy(sigBinary, 10, fileSig, 0, 64);

            // Preserve exact raw UTF-8 bytes of the trusted comment payload after "trusted comment: ".
            byte[] untrustedBody = new byte[lines[0].Length - UntrustedPrefix.Length];
            Buffer.BlockCopy(lines[0], UntrustedPrefix.Length, untrustedBody, 0, untrustedBody.Length);

            byte[] trustedBody = new byte[lines[2].Length - TrustedPrefix.Length];
            Buffer.BlockCopy(lines[2], TrustedPrefix.Length, trustedBody, 0, trustedBody.Length);

            return new ParsedMinisig
            {
                SigAlgo0 = sigBinary[0],
                SigAlgo1 = sigBinary[1],
                KeyId = keyId,
                FileSignature = fileSig,
                UntrustedCommentBytes = untrustedBody,
                TrustedCommentBytes = trustedBody,
                GlobalSignature = globalSig
            };
        }

        private static byte[] StripUtf8Bom(byte[] data)
        {
            if (data.Length >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF)
            {
                byte[] trimmed = new byte[data.Length - 3];
                Buffer.BlockCopy(data, 3, trimmed, 0, trimmed.Length);
                return trimmed;
            }
            return data;
        }

        private static byte[][] SplitNonEmptyTrailingNewlines(byte[] data)
        {
            int count = 0;
            int start = 0;
            for (int i = 0; i < data.Length; i++)
            {
                if (data[i] == (byte)'\n')
                {
                    count++;
                    start = i + 1;
                }
            }
            if (start < data.Length)
                count++;

            byte[][] lines = new byte[count][];
            int idx = 0;
            start = 0;
            for (int i = 0; i < data.Length; i++)
            {
                if (data[i] == (byte)'\n')
                {
                    int end = (i > start && data[i - 1] == (byte)'\r') ? i - 1 : i;
                    byte[] line = new byte[end - start];
                    Buffer.BlockCopy(data, start, line, 0, line.Length);
                    lines[idx++] = line;
                    start = i + 1;
                }
            }
            if (start < data.Length)
            {
                int end = (data[data.Length - 1] == (byte)'\r') ? data.Length - 1 : data.Length;
                byte[] line = new byte[end - start];
                Buffer.BlockCopy(data, start, line, 0, line.Length);
                lines[idx++] = line;
            }

            int trimmedCount = idx;
            while (trimmedCount > 0 && lines[trimmedCount - 1].Length == 0)
                trimmedCount--;
            if (trimmedCount == lines.Length)
                return lines;
            byte[][] trimmed = new byte[trimmedCount][];
            Array.Copy(lines, 0, trimmed, 0, trimmedCount);
            return trimmed;
        }

        private static bool StartsWith(byte[] data, byte[] prefix)
        {
            if (data.Length < prefix.Length)
                return false;
            for (int i = 0; i < prefix.Length; i++)
            {
                if (data[i] != prefix[i])
                    return false;
            }
            return true;
        }

        private static byte[] DecodeStrictBase64Bytes(byte[] rawLine, string label)
        {
            for (int i = 0; i < rawLine.Length; i++)
            {
                if (rawLine[i] >= 0x80)
                    throw new CryptographicException($"{label} contains non-ASCII bytes.");
            }
            string text = Encoding.ASCII.GetString(rawLine).Trim();
            if (string.IsNullOrEmpty(text))
                throw new CryptographicException($"{label} is empty.");
            try
            {
                return Convert.FromBase64String(text);
            }
            catch (FormatException ex)
            {
                throw new CryptographicException($"{label} is not valid Base64.", ex);
            }
        }
    }
}
