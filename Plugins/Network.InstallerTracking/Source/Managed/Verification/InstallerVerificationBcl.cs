// SPDX-License-Identifier: Apache-2.0
using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace Dumplings.Verification
{
    public static class InstallerHashUtility
    {
        public static string ComputeFileHashHex(string path, string algorithm)
        {
            if (string.IsNullOrWhiteSpace(path))
                throw new ArgumentException("File path is required.", nameof(path));
            HashAlgorithmName hashName = ParseHashAlgorithm(algorithm);
            using var hasher = IncrementalHash.CreateHash(hashName);
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1024 * 128, FileOptions.SequentialScan);
            byte[] buffer = new byte[1024 * 128];
            int read;
            while ((read = stream.Read(buffer, 0, buffer.Length)) > 0)
            {
                hasher.AppendData(buffer, 0, read);
            }
            return Convert.ToHexString(hasher.GetHashAndReset());
        }

        public static byte[] ComputeFileHashBytes(string path, HashAlgorithmName algorithm)
        {
            if (string.IsNullOrWhiteSpace(path))
                throw new ArgumentException("File path is required.", nameof(path));
            using var hasher = IncrementalHash.CreateHash(algorithm);
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1024 * 128, FileOptions.SequentialScan);
            byte[] buffer = new byte[1024 * 128];
            int read;
            while ((read = stream.Read(buffer, 0, buffer.Length)) > 0)
            {
                hasher.AppendData(buffer, 0, read);
            }
            return hasher.GetHashAndReset();
        }

        public static bool FixedTimeEqualsHex(string leftHex, string rightHex)
        {
            if (string.IsNullOrWhiteSpace(leftHex) || string.IsNullOrWhiteSpace(rightHex))
                return false;
            try
            {
                byte[] left = Convert.FromHexString(leftHex.Trim());
                byte[] right = Convert.FromHexString(rightHex.Trim());
                if (left.Length == 0 || left.Length != right.Length)
                    return false;
                return CryptographicOperations.FixedTimeEquals(left, right);
            }
            catch (FormatException)
            {
                return false;
            }
        }

        public static HashAlgorithmName ParseHashAlgorithm(string algorithm)
        {
            if (string.Equals(algorithm, "SHA256", StringComparison.OrdinalIgnoreCase))
                return HashAlgorithmName.SHA256;
            if (string.Equals(algorithm, "SHA384", StringComparison.OrdinalIgnoreCase))
                return HashAlgorithmName.SHA384;
            if (string.Equals(algorithm, "SHA512", StringComparison.OrdinalIgnoreCase))
                return HashAlgorithmName.SHA512;
            throw new ArgumentException($"Unsupported checksum hash algorithm '{algorithm}'. Allowed: SHA256, SHA384, SHA512.", nameof(algorithm));
        }
    }

    public sealed class PublicKeyVerificationResult
    {
        public string Profile { get; init; } = string.Empty;
        public string KeyType { get; init; } = string.Empty;
        public string Algorithm { get; init; } = string.Empty;
        public string PublicKeySha256 { get; init; } = string.Empty;
    }

    public static class PublicKeyVerifier
    {
        private const string OidNistP256 = "1.2.840.10045.3.1.7";
        private const string OidNistP384 = "1.3.132.0.34";
        private const string OidNistP521 = "1.3.132.0.35";

        public static PublicKeyVerificationResult VerifyFile(string filePath, byte[] publicKeyPemBytes, byte[] signatureRawBytes, string profile)
        {
            if (string.IsNullOrWhiteSpace(filePath))
                throw new ArgumentException("Target file path is required.", nameof(filePath));
            if (publicKeyPemBytes == null || publicKeyPemBytes.Length == 0)
                throw new ArgumentException("Pinned PEM public key is required.", nameof(publicKeyPemBytes));
            if (signatureRawBytes == null || signatureRawBytes.Length == 0)
                throw new ArgumentException("Detached signature bytes are required.", nameof(signatureRawBytes));
            if (string.IsNullOrWhiteSpace(profile))
                throw new ArgumentException("An explicit PublicKey verification Profile is required.", nameof(profile));

            string pemText = Encoding.UTF8.GetString(publicKeyPemBytes);
            string keySha256 = Convert.ToHexString(SHA256.HashData(publicKeyPemBytes));

            switch (profile)
            {
                case "EcdsaP256Sha256DerBase64":
                    VerifyEcdsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), OidNistP256, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "ECDSA-P256", Algorithm = "SHA256", PublicKeySha256 = keySha256 };

                case "EcdsaP384Sha384DerBase64":
                    VerifyEcdsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), OidNistP384, HashAlgorithmName.SHA384, DSASignatureFormat.Rfc3279DerSequence);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "ECDSA-P384", Algorithm = "SHA384", PublicKeySha256 = keySha256 };

                case "EcdsaP521Sha512DerBase64":
                    VerifyEcdsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), OidNistP521, HashAlgorithmName.SHA512, DSASignatureFormat.Rfc3279DerSequence);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "ECDSA-P521", Algorithm = "SHA512", PublicKeySha256 = keySha256 };

                case "EcdsaP256Sha256DerRaw":
                    VerifyEcdsa(filePath, pemText, signatureRawBytes, OidNistP256, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "ECDSA-P256", Algorithm = "SHA256", PublicKeySha256 = keySha256 };

                case "RsaPssSha256Base64":
                    VerifyRsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), HashAlgorithmName.SHA256, RSASignaturePadding.Pss);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "RSA-PSS", Algorithm = "SHA256", PublicKeySha256 = keySha256 };

                case "RsaPssSha512Base64":
                    VerifyRsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), HashAlgorithmName.SHA512, RSASignaturePadding.Pss);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "RSA-PSS", Algorithm = "SHA512", PublicKeySha256 = keySha256 };

                case "RsaPkcs1Sha256Base64":
                    VerifyRsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "RSA-PKCS1", Algorithm = "SHA256", PublicKeySha256 = keySha256 };

                case "RsaPkcs1Sha512Base64":
                    VerifyRsa(filePath, pemText, DecodeStrictBase64Signature(signatureRawBytes), HashAlgorithmName.SHA512, RSASignaturePadding.Pkcs1);
                    return new PublicKeyVerificationResult { Profile = profile, KeyType = "RSA-PKCS1", Algorithm = "SHA512", PublicKeySha256 = keySha256 };

                default:
                    throw new ArgumentException($"Unsupported PublicKey verification profile '{profile}'.", nameof(profile));
            }
        }

        private static byte[] DecodeStrictBase64Signature(byte[] rawBytes)
        {
            string text;
            try
            {
                text = new UTF8Encoding(false, true).GetString(rawBytes).Trim();
            }
            catch (DecoderFallbackException ex)
            {
                throw new CryptographicException("Base64 signature payload contains invalid UTF-8 bytes.", ex);
            }
            if (string.IsNullOrWhiteSpace(text))
                throw new CryptographicException("Base64 signature payload is empty.");
            try
            {
                byte[] decoded = Convert.FromBase64String(text);
                if (decoded.Length == 0)
                    throw new CryptographicException("Decoded Base64 signature is empty.");
                return decoded;
            }
            catch (FormatException ex)
            {
                throw new CryptographicException("Signature payload is not valid Base64.", ex);
            }
        }

        private static void VerifyEcdsa(string filePath, string pemText, byte[] signature, string expectedCurveOid, HashAlgorithmName hashAlgorithm, DSASignatureFormat format)
        {
            using var ecdsa = ECDsa.Create();
            try
            {
                ecdsa.ImportFromPem(pemText);
            }
            catch (Exception ex)
            {
                throw new CryptographicException($"Failed to import pinned ECDSA PEM public key: {ex.Message}", ex);
            }

            ECParameters parameters = ecdsa.ExportParameters(false);
            string actualOid = parameters.Curve.Oid?.Value ?? string.Empty;
            if (!string.Equals(actualOid, expectedCurveOid, StringComparison.Ordinal))
            {
                throw new CryptographicException($"Pinned ECDSA public key curve OID '{actualOid}' does not match required profile curve OID '{expectedCurveOid}'.");
            }

            byte[] hash = InstallerHashUtility.ComputeFileHashBytes(filePath, hashAlgorithm);
            if (!ecdsa.VerifyHash(hash, signature, format))
            {
                throw new CryptographicException("ECDSA detached signature verification failed.");
            }
        }

        private static void VerifyRsa(string filePath, string pemText, byte[] signature, HashAlgorithmName hashAlgorithm, RSASignaturePadding padding)
        {
            using var rsa = RSA.Create();
            try
            {
                rsa.ImportFromPem(pemText);
            }
            catch (Exception ex)
            {
                throw new CryptographicException($"Failed to import pinned RSA PEM public key: {ex.Message}", ex);
            }

            if (rsa.KeySize < 2048)
            {
                throw new CryptographicException($"Pinned RSA public key size ({rsa.KeySize} bits) is below the 2048-bit minimum.");
            }

            byte[] hash = InstallerHashUtility.ComputeFileHashBytes(filePath, hashAlgorithm);
            if (!rsa.VerifyHash(hash, signature, hashAlgorithm, padding))
            {
                throw new CryptographicException("RSA detached signature verification failed.");
            }
        }
    }

    public static class OpenPgpPacketInspector
    {
        // Validates that a binary detached OpenPGP signature consists strictly of one
        // complete RFC 4880 signature packet (tag 2) with exact EOF consumption and
        // zero trailing garbage bytes.
        public static void AssertSingleBinarySignaturePacket(byte[] data)
        {
            if (data == null || data.Length < 3)
                throw new InvalidDataException("Binary OpenPGP detached signature is empty or truncated.");

            int offset = 0;
            int packetCount = 0;
            while (offset < data.Length)
            {
                byte tagByte = data[offset++];
                if ((tagByte & 0x80) == 0)
                    throw new InvalidDataException("Binary OpenPGP detached signature has an invalid packet header (MSB not set).");

                int packetTag;
                long bodyLength;
                if ((tagByte & 0x40) != 0)
                {
                    // New packet format (RFC 4880 §4.2.2)
                    packetTag = tagByte & 0x3F;
                    if (offset >= data.Length)
                        throw new InvalidDataException("Truncated new-format OpenPGP packet length.");
                    byte first = data[offset++];
                    if (first < 192)
                    {
                        bodyLength = first;
                    }
                    else if (first < 224)
                    {
                        if (offset >= data.Length)
                            throw new InvalidDataException("Truncated 2-octet OpenPGP packet length.");
                        bodyLength = ((first - 192) << 8) + data[offset++] + 192;
                    }
                    else if (first == 255)
                    {
                        if (offset + 4 > data.Length)
                            throw new InvalidDataException("Truncated 5-octet OpenPGP packet length.");
                        bodyLength = ((long)data[offset] << 24)
                            | ((long)data[offset + 1] << 16)
                            | ((long)data[offset + 2] << 8)
                            | data[offset + 3];
                        offset += 4;
                    }
                    else
                    {
                        throw new InvalidDataException("Partial-body-length OpenPGP packets are not permitted in detached signatures.");
                    }
                }
                else
                {
                    // Old packet format (RFC 4880 §4.2.1)
                    packetTag = (tagByte >> 2) & 0x0F;
                    int lengthType = tagByte & 0x03;
                    if (lengthType == 0)
                    {
                        if (offset >= data.Length)
                            throw new InvalidDataException("Truncated 1-octet old-format OpenPGP packet length.");
                        bodyLength = data[offset++];
                    }
                    else if (lengthType == 1)
                    {
                        if (offset + 2 > data.Length)
                            throw new InvalidDataException("Truncated 2-octet old-format OpenPGP packet length.");
                        bodyLength = (data[offset] << 8) | data[offset + 1];
                        offset += 2;
                    }
                    else if (lengthType == 2)
                    {
                        if (offset + 4 > data.Length)
                            throw new InvalidDataException("Truncated 4-octet old-format OpenPGP packet length.");
                        bodyLength = ((long)data[offset] << 24)
                            | ((long)data[offset + 1] << 16)
                            | ((long)data[offset + 2] << 8)
                            | data[offset + 3];
                        offset += 4;
                    }
                    else
                    {
                        throw new InvalidDataException("Indeterminate-length OpenPGP packets are not permitted in detached signatures.");
                    }
                }

                if (packetTag != 2)
                    throw new InvalidDataException($"Binary OpenPGP detached signature contains unexpected packet tag {packetTag} (expected signature packet tag 2).");
                if (bodyLength <= 0 || bodyLength > data.Length - offset)
                    throw new InvalidDataException("Binary OpenPGP detached signature packet length is out of bounds.");

                offset += (int)bodyLength;
                packetCount++;
                if (packetCount > 1)
                    throw new InvalidDataException("Binary OpenPGP detached signature contains multiple packets; exactly one signature packet is required.");
            }

            if (packetCount != 1 || offset != data.Length)
                throw new InvalidDataException("Binary OpenPGP detached signature must contain exactly one complete signature packet.");
        }
    }
}
