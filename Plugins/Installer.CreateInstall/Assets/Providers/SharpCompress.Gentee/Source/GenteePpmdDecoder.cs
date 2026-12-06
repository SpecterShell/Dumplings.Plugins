// SPDX-License-Identifier: LGPL-2.1-or-later
// Managed SharpCompress companion provider for Gentee's modified PPMd-I model.

using System;
using System.Buffers;
using System.IO;
using SharpCompress.Compressors.PPMd.I1;

namespace SharpCompress.Compressors.PPMd.Gentee;

/// <summary>
/// Stateful provider for the Gentee PPMd-I variant used by GEA archives.
/// </summary>
public sealed class GenteePpmdDecoder : IDisposable
{
    private readonly int _allocatorSize;
    private readonly Model _model = new(gentee: true);
    private bool _disposed;

    /// <summary>
    /// Create one stateful decoder for a GEA archive.
    /// </summary>
    /// <param name="allocatorSize">
    /// PPMd model memory in bytes from the GEA archive header. The model is retained
    /// across order-1 continuation records until this instance is disposed.
    /// </param>
    public GenteePpmdDecoder(int allocatorSize)
    {
        if (allocatorSize <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(allocatorSize));
        }
        _allocatorSize = allocatorSize;
    }

    /// <summary>
    /// Decode one bounded GEA PPMd record and preserve its model for continuation records.
    /// </summary>
    /// <param name="input">Readable stream positioned at the record's range-coded bytes.</param>
    /// <param name="compressedSize">Exact record size from the GEA block header, in bytes.</param>
    /// <param name="outputSize">Exact expanded block size from the GEA catalog, in bytes.</param>
    /// <param name="modelOrder">
    /// Orders 2 through 16 initialize a model; order 1 continues the retained model while
    /// starting a new independent range stream.
    /// </param>
    /// <returns>The exact expanded bytes for the record.</returns>
    /// <exception cref="InvalidDataException">
    /// The stream is truncated, consumes a different byte count, lacks its PPMd end marker,
    /// or produces a different output length.
    /// </exception>
    public byte[] DecodeBlock(Stream input, int compressedSize, int outputSize, int modelOrder)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(GenteePpmdDecoder));
        }
        if (input is null)
        {
            throw new ArgumentNullException(nameof(input));
        }
        if (compressedSize <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(compressedSize));
        }
        if (outputSize <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(outputSize));
        }
        if (modelOrder is < 1 or > Model.MAXIMUM_ORDER)
        {
            throw new ArgumentOutOfRangeException(nameof(modelOrder));
        }

        // Read at most the declared compressed record into a pooled buffer so the range
        // decoder never over-reads into the next GEA record and avoids virtual ReadByte calls.
        var rented = ArrayPool<byte>.Shared.Rent(compressedSize);
        try
        {
            var available = 0;
            while (available < compressedSize)
            {
                var read = input.Read(rented, available, compressedSize - available);
                if (read == 0)
                {
                    break;
                }
                available += read;
            }

            var output = new byte[outputSize];
            var consumed = _model.DecodeGenteeBlock(
                rented.AsSpan(0, available),
                output.AsSpan(0, outputSize),
                modelOrder,
                _allocatorSize
            );
            if (consumed != compressedSize)
            {
                throw new InvalidDataException(
                    $"The Gentee PPMd block consumed {consumed} of {compressedSize} bytes."
                );
            }
            return output;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    /// <summary>
    /// Decode one bounded GEA PPMd record from caller-owned buffers without intermediate allocations.
    /// </summary>
    /// <param name="input">Buffer containing the record's range-coded bytes.</param>
    /// <param name="inputOffset">Start offset in <paramref name="input"/>.</param>
    /// <param name="compressedSize">Exact record size from the GEA block header, in bytes.</param>
    /// <param name="output">Destination buffer receiving the expanded bytes.</param>
    /// <param name="outputOffset">Start offset in <paramref name="output"/>.</param>
    /// <param name="outputSize">Exact expanded block size from the GEA catalog, in bytes.</param>
    /// <param name="modelOrder">
    /// Orders 2 through 16 initialize a model; order 1 continues the retained model while
    /// starting a new independent range stream.
    /// </param>
    public void DecodeBlockInto(
        byte[] input,
        int inputOffset,
        int compressedSize,
        byte[] output,
        int outputOffset,
        int outputSize,
        int modelOrder
    )
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(GenteePpmdDecoder));
        }
        if (input is null)
        {
            throw new ArgumentNullException(nameof(input));
        }
        if (output is null)
        {
            throw new ArgumentNullException(nameof(output));
        }
        if (compressedSize <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(compressedSize));
        }
        if (outputSize <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(outputSize));
        }
        if (inputOffset < 0 || inputOffset > input.Length - compressedSize)
        {
            throw new ArgumentOutOfRangeException(nameof(inputOffset));
        }
        if (outputOffset < 0 || outputOffset > output.Length - outputSize)
        {
            throw new ArgumentOutOfRangeException(nameof(outputOffset));
        }
        if (modelOrder is < 1 or > Model.MAXIMUM_ORDER)
        {
            throw new ArgumentOutOfRangeException(nameof(modelOrder));
        }

        var consumed = _model.DecodeGenteeBlock(
            input.AsSpan(inputOffset, compressedSize),
            output.AsSpan(outputOffset, outputSize),
            modelOrder,
            _allocatorSize
        );
        if (consumed != compressedSize)
        {
            throw new InvalidDataException(
                $"The Gentee PPMd block consumed {consumed} of {compressedSize} bytes."
            );
        }
    }

    public void Dispose()
    {
        if (!_disposed)
        {
            _disposed = true;
            _model.Dispose();
        }
        GC.SuppressFinalize(this);
    }
}
