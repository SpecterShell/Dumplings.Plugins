// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.Management.Automation;

namespace Dumplings.InstallerParsers.NSIS
{
    public static class NsisEntryBatch
    {
        /// <summary>Materializes fixed-width NSIS entries with their original PowerShell property types.</summary>
        /// <param name="bytes">Bounded command block containing little-endian words.</param>
        /// <param name="count">Number of entries declared by the block table.</param>
        /// <param name="words">Number of words per entry: seven for standard NSIS or nine for NSISBI.</param>
        /// <param name="layoutOpcodes">Existing shifted NSISBI mapping, or null for an unshifted layout.</param>
        /// <returns>Records in file order, or null when the caller must use the existing opcode conversion.</returns>
        public static PSObject[] Decode(byte[] bytes, int count, int words, int[] layoutOpcodes)
        {
            if (words != 7 && words != 9) throw new ArgumentOutOfRangeException(nameof(words));
            int width = words * sizeof(int);
            if (count < 0 || count > bytes.Length / width) throw new ArgumentOutOfRangeException(nameof(count));

            // Check the whole table before allocating records. The PowerShell loop handles
            // opcodes outside the lookup and preserves its signed conversion errors.
            for (int i = 0; i < count; i++)
            {
                uint opcode = BitConverter.ToUInt32(bytes, i * width);
                if (opcode > int.MaxValue || (layoutOpcodes != null && opcode >= layoutOpcodes.Length)) return null;
            }

            var entries = new PSObject[count];
            for (int i = 0; i < entries.Length; i++)
            {
                var raw = new uint[words];
                var values = new int[words];
                Buffer.BlockCopy(bytes, i * width, raw, 0, width);
                Buffer.BlockCopy(bytes, i * width, values, 0, width);
                int layout = layoutOpcodes == null ? (int)raw[0] : layoutOpcodes[raw[0]];
                var record = new PSObject();
                record.Properties.Add(new PSNoteProperty("Opcode", layout));
                record.Properties.Add(new PSNoteProperty("RawOpcode", raw[0]));
                record.Properties.Add(new PSNoteProperty("LayoutOpcode", layout));
                record.Properties.Add(new PSNoteProperty("Raw", raw));
                record.Properties.Add(new PSNoteProperty("Values", values));
                entries[i] = record;
            }
            return entries;
        }
    }
}
