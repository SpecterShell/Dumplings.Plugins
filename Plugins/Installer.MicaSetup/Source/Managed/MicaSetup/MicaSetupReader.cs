// SPDX-License-Identifier: Apache-2.0
// Format sources: https://github.com/lemutec/MicaSetup and
// https://github.com/dotnet/runtime/blob/main/src/libraries/System.Private.CoreLib/src/System/Resources/ResourceReader.cs

using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Reflection.Metadata;
using System.Reflection.Metadata.Ecma335;
using System.Reflection.PortableExecutable;
using System.Text;

namespace Dumplings.MicaSetup
{
    /// <summary>Describes one primitive or stream value stored in a WPF .g.resources container.</summary>
    public sealed class MicaSetupResourceEntry
    {
        public string ContainerName { get; set; } = string.Empty;
        public string Name { get; set; } = string.Empty;
        public int TypeCode { get; set; }
        public string TypeName { get; set; } = string.Empty;
        public long Offset { get; set; }
        public long Length { get; set; }
        public object Value { get; set; }
    }

    /// <summary>Describes one statically evaluated assignment to MicaSetup.Option.</summary>
    public sealed class MicaSetupOptionEvidence
    {
        public string Name { get; set; } = string.Empty;
        public object Value { get; set; }
        public bool IsResolved { get; set; }
        public string Expression { get; set; } = string.Empty;
        public string Method { get; set; } = string.Empty;
        public int IlOffset { get; set; }
        public int ArrayLength { get; set; } = -1;
    }

    /// <summary>Describes one literal Microsoft.Win32.Registry.SetValue call found in managed installer code.</summary>
    public sealed class MicaSetupRegistryWriteEvidence
    {
        public string Key { get; set; } = string.Empty;
        public string Name { get; set; } = string.Empty;
        public object Value { get; set; }
        public int? ValueKind { get; set; }
        public bool IsResolved { get; set; }
        public string Method { get; set; } = string.Empty;
        public int IlOffset { get; set; }
    }

    /// <summary>Contains bounded CLR and WPF-resource evidence consumed by the PowerShell parser.</summary>
    public sealed class MicaSetupManagedInfo
    {
        public string FileKind { get; set; } = string.Empty;
        public bool HasOptionType { get; set; }
        public bool HasUseOptionsMethod { get; set; }
        public bool HasPackType { get; set; }
        public bool HasUsePackMethod { get; set; }
        public string BuilderGeneration { get; set; } = string.Empty;
        public string ConfigurationModel { get; set; } = string.Empty;
        public string TargetFramework { get; set; } = string.Empty;
        public string RequestExecutionLevel { get; set; } = string.Empty;
        public bool? UseElevated { get; set; }
        public bool? UseTempPathFork { get; set; }
        public string SingleInstanceMutex { get; set; } = string.Empty;
        public string AssemblyName { get; set; } = string.Empty;
        public string AssemblyTitle { get; set; } = string.Empty;
        public string AssemblyProduct { get; set; } = string.Empty;
        public string AssemblyCompany { get; set; } = string.Empty;
        public string AssemblyVersion { get; set; } = string.Empty;
        public List<MicaSetupResourceEntry> Resources { get; } = new List<MicaSetupResourceEntry>();
        public List<MicaSetupOptionEvidence> Options { get; } = new List<MicaSetupOptionEvidence>();
        public List<MicaSetupRegistryWriteEvidence> RegistryWrites { get; } = new List<MicaSetupRegistryWriteEvidence>();
        public List<string> Evidence { get; } = new List<string>();
        public List<string> Warnings { get; } = new List<string>();
    }

    internal sealed class TypeNameProvider : ISignatureTypeProvider<string, object>
    {
        private readonly MetadataReader _reader;

        internal TypeNameProvider(MetadataReader reader) { _reader = reader; }

        public string GetArrayType(string elementType, ArrayShape shape) { return elementType + "[]"; }
        public string GetByReferenceType(string elementType) { return elementType + "&"; }
        public string GetFunctionPointerType(MethodSignature<string> signature) { return "method"; }
        public string GetGenericInstantiation(string genericType, System.Collections.Immutable.ImmutableArray<string> typeArguments) { return genericType; }
        public string GetGenericMethodParameter(object genericContext, int index) { return "!!" + index; }
        public string GetGenericTypeParameter(object genericContext, int index) { return "!" + index; }
        public string GetModifiedType(string modifier, string unmodifiedType, bool isRequired) { return unmodifiedType; }
        public string GetPinnedType(string elementType) { return elementType; }
        public string GetPointerType(string elementType) { return elementType + "*"; }
        public string GetPrimitiveType(PrimitiveTypeCode typeCode) { return "System." + typeCode; }
        public string GetSZArrayType(string elementType) { return elementType + "[]"; }
        public string GetTypeFromDefinition(MetadataReader reader, TypeDefinitionHandle handle, byte rawTypeKind) { return MicaSetupReader.GetTypeName(reader, handle); }
        public string GetTypeFromReference(MetadataReader reader, TypeReferenceHandle handle, byte rawTypeKind) { return MicaSetupReader.GetTypeName(reader, handle); }
        public string GetTypeFromSpecification(MetadataReader reader, object genericContext, TypeSpecificationHandle handle, byte rawTypeKind)
        {
            return reader.GetTypeSpecification(handle).DecodeSignature(this, genericContext);
        }
    }

    internal sealed class MethodReferenceInfo
    {
        internal string DeclaringType = string.Empty;
        internal string Name = string.Empty;
        internal int ParameterCount;
        internal bool IsInstance;
        internal string ReturnType = string.Empty;
        internal string[] ParameterTypes = Array.Empty<string>();
    }

    internal sealed class SymbolicValue
    {
        internal object Value;
        internal bool Resolved;
        internal string Expression = "unknown";
        internal int ArrayLength = -1;
        internal int LocalAddress = -1;

        internal bool FullyResolved
        {
            get
            {
                if (!Resolved) { return false; }
                if (Value is SymbolicObject symbolicObject) { return symbolicObject.IsResolved; }
                if (Value is SymbolicArray symbolicArray) { return symbolicArray.IsResolved; }
                return true;
            }
        }

        internal static SymbolicValue Constant(object value, string expression = null)
        {
            return new SymbolicValue { Value = value, Resolved = true, Expression = expression ?? (value == null ? "null" : value.ToString()) };
        }

        internal static SymbolicValue Unknown(string expression)
        {
            return new SymbolicValue { Resolved = false, Expression = expression ?? "unknown" };
        }

        internal static SymbolicValue Array(int length)
        {
            if (length < 0 || length > 65536) { return Unknown("array[" + length + "]"); }
            return new SymbolicValue { Resolved = length == 0, Value = new SymbolicArray(length), Expression = "array[" + length + "]", ArrayLength = length };
        }

        internal static SymbolicValue Object(string typeName)
        {
            SymbolicObject value = new SymbolicObject(typeName);
            if (typeName == "MicaSetup.Helper.CloseApplicationInfo")
            {
                // These defaults are emitted by the official model's parameterless constructor.
                value.Properties["Target"] = Constant(string.Empty);
                value.Properties["Description"] = Constant(null);
                value.Properties["WindowTitle"] = Constant(null);
                value.Properties["CloseMessage"] = Constant(true);
                value.Properties["RebootPrompt"] = Constant(false);
                value.Properties["TerminateProcess"] = Constant(true);
                value.Properties["Timeout"] = Constant(5);
            }
            return new SymbolicValue { Value = value, Resolved = value.IsResolved, Expression = "new " + typeName };
        }

        internal SymbolicValue Clone()
        {
            return new SymbolicValue { Value = Value, Resolved = Resolved, Expression = Expression, ArrayLength = ArrayLength, LocalAddress = LocalAddress };
        }
    }

    /// <summary>Tracks compiler-emitted array initializers without constructing target types.</summary>
    internal sealed class SymbolicArray
    {
        internal readonly SymbolicValue[] Items;

        internal SymbolicArray(int length) { Items = new SymbolicValue[length]; }

        internal bool IsResolved
        {
            get { return Items.All(item => item != null && item.FullyResolved); }
        }
    }

    /// <summary>Tracks one supported builder-generated object initializer without instantiating it.</summary>
    internal sealed class SymbolicObject
    {
        internal readonly string TypeName;
        internal readonly Dictionary<string, SymbolicValue> Properties = new Dictionary<string, SymbolicValue>(StringComparer.Ordinal);

        internal SymbolicObject(string typeName) { TypeName = typeName; }

        internal bool IsResolved
        {
            get { return Properties.Values.All(value => value != null && value.Resolved); }
        }
    }

    internal sealed class IlInstruction
    {
        internal int Offset;
        internal OpCode OpCode;
        internal object Operand;
        internal int NextOffset;
    }

    /// <summary>
    /// Reads MicaSetup's managed metadata and nested WPF resources without loading the target assembly.
    /// Caller-owned streams are left open and their original position is restored.
    /// </summary>
    public static class MicaSetupReader
    {
        private const uint ResourceManagerMagic = 0xBEEFCACE;
        private const int ResourceTypeString = 1;
        private const int ResourceTypeByteArray = 32;
        private const int ResourceTypeStream = 33;
        private const int ResourceTypeStartOfUserTypes = 64;

        private const byte TokenFlagOptionSetter = 1;
        private const byte TokenFlagUseElevated = 2;
        private const byte TokenFlagHostSetting = 4;
        private const byte TokenFlagRegistryWrite = 8;

        private static readonly Encoding StrictUtf8 = new UTF8Encoding(false, true);
        private static readonly Encoding StrictUtf16Le = new UnicodeEncoding(false, false, true);
        private static readonly OpCode[] SingleByteOpCodes;
        private static readonly bool[] SingleByteValid;
        private static readonly OpCode[] TwoByteOpCodes;
        private static readonly bool[] TwoByteValid;

        static MicaSetupReader()
        {
            SingleByteOpCodes = new OpCode[256];
            SingleByteValid = new bool[256];
            TwoByteOpCodes = new OpCode[256];
            TwoByteValid = new bool[256];
            foreach (FieldInfo field in typeof(OpCodes).GetFields(BindingFlags.Public | BindingFlags.Static))
            {
                if (field.FieldType != typeof(OpCode)) { continue; }
                OpCode opCode = (OpCode)field.GetValue(null);
                ushort raw = unchecked((ushort)opCode.Value);
                if ((raw & 0xFF00) == 0xFE00)
                {
                    int idx = raw & 0xFF;
                    TwoByteOpCodes[idx] = opCode;
                    TwoByteValid[idx] = true;
                }
                else if (raw < 256)
                {
                    SingleByteOpCodes[raw] = opCode;
                    SingleByteValid[raw] = true;
                }
            }
        }

        public static MicaSetupManagedInfo Analyze(string path, int maximumResources = 8192, int maximumMethods = 32768, int maximumInstructions = 250000)
        {
            if (path == null) { throw new ArgumentNullException(nameof(path)); }
            using (FileStream stream = new FileStream(Path.GetFullPath(path), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                return Analyze(stream, maximumResources, maximumMethods, maximumInstructions);
            }
        }

        public static MicaSetupManagedInfo Analyze(Stream stream, int maximumResources = 8192, int maximumMethods = 32768, int maximumInstructions = 250000)
        {
            if (stream == null) { throw new ArgumentNullException(nameof(stream)); }
            if (!stream.CanRead || !stream.CanSeek) { throw new ArgumentException("The MicaSetup reader requires a readable, seekable stream.", nameof(stream)); }
            if (maximumResources < 1 || maximumMethods < 1 || maximumInstructions < 1) { throw new ArgumentOutOfRangeException("Parser limits must be positive."); }

            long originalPosition = stream.Position;
            try
            {
                stream.Position = 0;
                using (PEReader peReader = new PEReader(stream, PEStreamOptions.LeaveOpen))
                {
                    if (!peReader.HasMetadata || peReader.PEHeaders.CorHeader == null) { throw new BadImageFormatException("The PE does not contain CLR metadata."); }
                    MetadataReader reader = peReader.GetMetadataReader();
                    MicaSetupManagedInfo result = new MicaSetupManagedInfo();
                    Characteristics characteristics = peReader.PEHeaders.CoffHeader.Characteristics;
                    result.FileKind = (characteristics & Characteristics.Dll) != 0 ? "Dll" :
                        ((characteristics & Characteristics.ExecutableImage) != 0 ? "Executable" : "UnknownPE");
                    ReadIdentity(reader, result);
                    ReadTypeAndMethodEvidence(peReader, reader, result, maximumMethods, maximumInstructions);
                    ReadWpfResources(stream, peReader, reader, result, maximumResources);
                    return result;
                }
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }

        private static void ReadIdentity(MetadataReader reader, MicaSetupManagedInfo result)
        {
            AssemblyDefinition assembly = reader.GetAssemblyDefinition();
            result.AssemblyName = reader.GetString(assembly.Name);
            result.AssemblyVersion = assembly.Version.ToString();
            foreach (CustomAttributeHandle handle in assembly.GetCustomAttributes())
            {
                CustomAttribute attribute = reader.GetCustomAttribute(handle);
                string typeName = GetAttributeTypeName(reader, attribute.Constructor);
                string value = ReadSingleStringAttribute(reader, attribute);
                if (typeName.EndsWith("TargetFrameworkAttribute", StringComparison.Ordinal)) { result.TargetFramework = value ?? string.Empty; }
                else if (typeName.EndsWith("RequestExecutionLevelAttribute", StringComparison.Ordinal)) { result.RequestExecutionLevel = value ?? string.Empty; }
                else if (typeName.EndsWith("AssemblyTitleAttribute", StringComparison.Ordinal)) { result.AssemblyTitle = value ?? string.Empty; }
                else if (typeName.EndsWith("AssemblyProductAttribute", StringComparison.Ordinal)) { result.AssemblyProduct = value ?? string.Empty; }
                else if (typeName.EndsWith("AssemblyCompanyAttribute", StringComparison.Ordinal)) { result.AssemblyCompany = value ?? string.Empty; }
            }
        }

        private static void ReadTypeAndMethodEvidence(PEReader peReader, MetadataReader reader, MicaSetupManagedInfo result, int maximumMethods, int maximumInstructions)
        {
            HashSet<string> optionMembers = new HashSet<string>(StringComparer.Ordinal);
            Dictionary<int, byte> interestingTokens = new Dictionary<int, byte>();
            int methodCount = 0;
            foreach (TypeDefinitionHandle typeHandle in reader.TypeDefinitions)
            {
                TypeDefinition type = reader.GetTypeDefinition(typeHandle);
                bool isMicaOptionType = IsMicaOptionTypeDef(reader, type);
                bool isMicaPackType = !isMicaOptionType && IsMicaPackTypeDef(reader, type);
                bool isMicaNamespace = isMicaOptionType || isMicaPackType || IsMicaNamespaceDef(reader, type);
                bool isRegistryType = !isMicaNamespace && IsRegistryTypeDef(reader, type);

                // MicaSetup 1.1 introduced MicaSetup.Core.Option while retaining the UsePack host
                // method. Later releases moved Option to the root namespace and renamed the host
                // method to UseOptions. Both layouts expose the same compiled option semantics.
                if (isMicaOptionType)
                {
                    result.HasOptionType = true;
                    foreach (PropertyDefinitionHandle propertyHandle in type.GetProperties())
                    {
                        optionMembers.Add(reader.GetString(reader.GetPropertyDefinition(propertyHandle).Name));
                    }
                }
                else if (isMicaPackType)
                {
                    result.HasPackType = true;
                    foreach (PropertyDefinitionHandle propertyHandle in type.GetProperties())
                    {
                        optionMembers.Add(reader.GetString(reader.GetPropertyDefinition(propertyHandle).Name));
                    }
                }

                bool checkMethods = isMicaNamespace || isRegistryType;
                foreach (MethodDefinitionHandle methodHandle in type.GetMethods())
                {
                    if (++methodCount > maximumMethods) { throw new InvalidDataException("The CLR method table exceeds the configured MicaSetup parser limit."); }
                    if (!checkMethods) { continue; }
                    MethodDefinition method = reader.GetMethodDefinition(methodHandle);
                    byte flags = 0;
                    if (isMicaNamespace)
                    {
                        if (reader.StringComparer.Equals(method.Name, "UseOptions")) { result.HasUseOptionsMethod = true; }
                        else if (reader.StringComparer.Equals(method.Name, "UsePack")) { result.HasUsePackMethod = true; }
                        else if (reader.StringComparer.Equals(method.Name, "UseElevated")) { flags |= TokenFlagUseElevated; }
                        else if (reader.StringComparer.Equals(method.Name, "UseSingleInstance") || reader.StringComparer.Equals(method.Name, "UseTempPathFork")) { flags |= TokenFlagHostSetting; }
                        if ((isMicaOptionType || isMicaPackType) && reader.StringComparer.StartsWith(method.Name, "set_")) { flags |= TokenFlagOptionSetter; }
                    }
                    else if (isRegistryType && reader.StringComparer.Equals(method.Name, "SetValue"))
                    {
                        flags |= TokenFlagRegistryWrite;
                    }
                    if (flags != 0)
                    {
                        interestingTokens[MetadataTokens.GetToken(methodHandle)] = flags;
                    }
                }
            }

            // v1.0 embeds MicaSetup.Core through Costura, so Pack is a TypeRef/MemberRef in the outer
            // setup rather than a TypeDef. The generated initializer still calls its property setters
            // directly, which is sufficient structural evidence without decompressing or loading the DLL.
            foreach (MemberReferenceHandle memberHandle in reader.MemberReferences)
            {
                MemberReference member = reader.GetMemberReference(memberHandle);
                ClassifyParentHandle(reader, member.Parent, out bool isOptionOrPack, out bool isPack, out bool isMicaNamespace, out bool isRegistry);
                if (!isMicaNamespace && !isRegistry) { continue; }

                if (isPack)
                {
                    if (reader.StringComparer.StartsWith(member.Name, "set_") || reader.StringComparer.StartsWith(member.Name, "get_"))
                    {
                        string memberName = reader.GetString(member.Name);
                        result.HasPackType = true;
                        optionMembers.Add(memberName.Substring(4));
                    }
                }

                if (member.GetKind() != MemberReferenceKind.Method) { continue; }
                byte flags = 0;
                if (isOptionOrPack && reader.StringComparer.StartsWith(member.Name, "set_")) { flags |= TokenFlagOptionSetter; }
                if (isMicaNamespace)
                {
                    if (reader.StringComparer.Equals(member.Name, "UseElevated")) { flags |= TokenFlagUseElevated; }
                    else if (reader.StringComparer.Equals(member.Name, "UseSingleInstance") || reader.StringComparer.Equals(member.Name, "UseTempPathFork")) { flags |= TokenFlagHostSetting; }
                }
                if (isRegistry && reader.StringComparer.Equals(member.Name, "SetValue")) { flags |= TokenFlagRegistryWrite; }
                if (flags != 0)
                {
                    interestingTokens[MetadataTokens.GetToken(memberHandle)] = flags;
                }
            }

            result.ConfigurationModel = result.HasPackType ? "Pack" :
                (optionMembers.Contains("IsUninstLower") || optionMembers.Contains("IsUseInstallPathPreferAppDataLocalPrograms") ? "OptionModern" :
                (result.HasOptionType ? "OptionLegacy" : string.Empty));
            result.BuilderGeneration = result.ConfigurationModel == "OptionModern" ? "v2" :
                (result.ConfigurationModel == "Pack" || result.ConfigurationModel == "OptionLegacy" ? "v1" : string.Empty);
            if (result.HasOptionType) { result.Evidence.Add("CLR type MicaSetup.Option"); }
            if (result.HasUseOptionsMethod) { result.Evidence.Add("MicaSetup UseOptions host-builder method"); }
            if (result.HasPackType) { result.Evidence.Add("CLR type MicaSetup.Core.Pack"); }
            if (result.HasUsePackMethod) { result.Evidence.Add("MicaSetup UsePack host-builder method"); }
            if (!string.IsNullOrEmpty(result.ConfigurationModel)) { result.Evidence.Add("MicaSetup " + result.ConfigurationModel + " configuration model (" + result.BuilderGeneration + "-compatible)"); }

            Dictionary<string, MicaSetupOptionEvidence> assignments = new Dictionary<string, MicaSetupOptionEvidence>(StringComparer.Ordinal);
            TypeNameProvider typeNameProvider = new TypeNameProvider(reader);
            Dictionary<int, MethodReferenceInfo> methodCache = new Dictionary<int, MethodReferenceInfo>();
            int totalInstructions = 0;
            foreach (MethodDefinitionHandle methodHandle in reader.MethodDefinitions)
            {
                MethodDefinition method = reader.GetMethodDefinition(methodHandle);
                if (method.RelativeVirtualAddress == 0) { continue; }
                MethodBodyBlock body;
                try { body = peReader.GetMethodBody(method.RelativeVirtualAddress); }
                catch (BadImageFormatException ex) { result.Warnings.Add("Skipped malformed CLR method body: " + ex.Message); continue; }
                int instructionCount = ScanMethodBody(
                    body.GetILReader(),
                    reader,
                    interestingTokens,
                    out int optionSetterCount,
                    out bool containsUseElevated,
                    out bool containsHostSetting,
                    out bool containsLiteralRegistryWrite);
                totalInstructions += instructionCount;
                if (totalInstructions > maximumInstructions) { throw new InvalidDataException("The CLR instruction count exceeds the configured MicaSetup parser limit."); }
                if (optionSetterCount < 4 && !containsUseElevated && !containsHostSetting && !containsLiteralRegistryWrite) { continue; }
                List<IlInstruction> instructions = DecodeInstructions(body.GetILReader());
                string declaringType = GetTypeName(reader, method.GetDeclaringType());
                string displayName = declaringType + "::" + reader.GetString(method.Name);
                Dictionary<string, MicaSetupOptionEvidence> targetAssignments = optionSetterCount >= 4
                    ? assignments
                    : new Dictionary<string, MicaSetupOptionEvidence>(StringComparer.Ordinal);
                EvaluateMethod(reader, typeNameProvider, methodCache, instructions, body.LocalSignature, displayName, targetAssignments, result, optionSetterCount >= 4);
            }

            foreach (MicaSetupOptionEvidence evidence in assignments.Values.OrderBy(value => value.Name, StringComparer.Ordinal)) { result.Options.Add(evidence); }
        }

        private static bool IsMicaOptionTypeDef(MetadataReader reader, TypeDefinition type)
        {
            if (!reader.StringComparer.Equals(type.Name, "Option")) { return false; }
            return reader.StringComparer.Equals(type.Namespace, "MicaSetup") || reader.StringComparer.Equals(type.Namespace, "MicaSetup.Core");
        }

        private static bool IsMicaPackTypeDef(MetadataReader reader, TypeDefinition type)
        {
            return reader.StringComparer.Equals(type.Name, "Pack") && reader.StringComparer.Equals(type.Namespace, "MicaSetup.Core");
        }

        private static bool IsMicaNamespaceDef(MetadataReader reader, TypeDefinition type)
        {
            return reader.StringComparer.Equals(type.Namespace, "MicaSetup") || reader.StringComparer.StartsWith(type.Namespace, "MicaSetup.");
        }

        private static bool IsRegistryTypeDef(MetadataReader reader, TypeDefinition type)
        {
            return reader.StringComparer.Equals(type.Name, "Registry") && reader.StringComparer.Equals(type.Namespace, "Microsoft.Win32");
        }

        private static void ClassifyParentHandle(MetadataReader reader, EntityHandle handle, out bool isOptionOrPack, out bool isPack, out bool isMicaNamespace, out bool isRegistry)
        {
            isOptionOrPack = false;
            isPack = false;
            isMicaNamespace = false;
            isRegistry = false;
            if (handle.Kind == HandleKind.TypeDefinition)
            {
                TypeDefinition type = reader.GetTypeDefinition((TypeDefinitionHandle)handle);
                bool isOption = IsMicaOptionTypeDef(reader, type);
                isPack = !isOption && IsMicaPackTypeDef(reader, type);
                isOptionOrPack = isOption || isPack;
                isMicaNamespace = isOptionOrPack || IsMicaNamespaceDef(reader, type);
                isRegistry = !isMicaNamespace && IsRegistryTypeDef(reader, type);
            }
            else if (handle.Kind == HandleKind.TypeReference)
            {
                TypeReference type = reader.GetTypeReference((TypeReferenceHandle)handle);
                bool isOption = reader.StringComparer.Equals(type.Name, "Option") &&
                    (reader.StringComparer.Equals(type.Namespace, "MicaSetup") || reader.StringComparer.Equals(type.Namespace, "MicaSetup.Core"));
                isPack = !isOption && reader.StringComparer.Equals(type.Name, "Pack") && reader.StringComparer.Equals(type.Namespace, "MicaSetup.Core");
                isOptionOrPack = isOption || isPack;
                isMicaNamespace = isOptionOrPack || reader.StringComparer.Equals(type.Namespace, "MicaSetup") || reader.StringComparer.StartsWith(type.Namespace, "MicaSetup.");
                isRegistry = !isMicaNamespace && reader.StringComparer.Equals(type.Name, "Registry") && reader.StringComparer.Equals(type.Namespace, "Microsoft.Win32");
            }
            else if (handle.Kind == HandleKind.TypeSpecification)
            {
                string typeName = GetTypeName(reader, handle);
                isPack = typeName == "MicaSetup.Core.Pack";
                isOptionOrPack = IsMicaSetupConfigurationType(typeName);
                isMicaNamespace = isOptionOrPack || typeName.StartsWith("MicaSetup.", StringComparison.Ordinal);
                isRegistry = typeName == "Microsoft.Win32.Registry";
            }
        }

        private static int ScanMethodBody(
            BlobReader ilReader,
            MetadataReader reader,
            Dictionary<int, byte> interestingTokens,
            out int optionSetterCount,
            out bool containsUseElevated,
            out bool containsHostSetting,
            out bool containsLiteralRegistryWrite)
        {
            optionSetterCount = 0;
            containsUseElevated = false;
            containsHostSetting = false;
            containsLiteralRegistryWrite = false;
            int count = 0;

            while (ilReader.RemainingBytes > 0)
            {
                byte first = ilReader.ReadByte();
                OpCode opCode;
                if (first == 0xFE)
                {
                    if (ilReader.RemainingBytes == 0) { throw new InvalidDataException("A CLR instruction prefix is truncated."); }
                    byte second = ilReader.ReadByte();
                    if (!TwoByteValid[second]) { throw new InvalidDataException("Unknown CLR opcode 0xFE" + second.ToString("X2") + "."); }
                    opCode = TwoByteOpCodes[second];
                }
                else
                {
                    if (!SingleByteValid[first]) { throw new InvalidDataException("Unknown CLR opcode 0x" + first.ToString("X4") + "."); }
                    opCode = SingleByteOpCodes[first];
                }

                switch (opCode.OperandType)
                {
                    case OperandType.InlineNone:
                        break;
                    case OperandType.ShortInlineI:
                    case OperandType.ShortInlineVar:
                    case OperandType.ShortInlineBrTarget:
                        if (ilReader.RemainingBytes < 1) { throw new EndOfStreamException("A CLR instruction is truncated."); }
                        ilReader.Offset += 1;
                        break;
                    case OperandType.InlineVar:
                        if (ilReader.RemainingBytes < 2) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        ilReader.Offset += 2;
                        break;
                    case OperandType.InlineI8:
                    case OperandType.InlineR:
                        if (ilReader.RemainingBytes < 8) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        ilReader.Offset += 8;
                        break;
                    case OperandType.InlineSwitch:
                        {
                            if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                            int targetCount = ilReader.ReadInt32();
                            if (targetCount < 0 || targetCount > 65536) { throw new InvalidDataException("A CLR switch table exceeds parser limits."); }
                            long tableBytes = (long)targetCount * 4L;
                            if (tableBytes > ilReader.RemainingBytes) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                            ilReader.Offset += (int)tableBytes;
                            break;
                        }
                    default:
                        {
                            if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                            if (first == 0x28 || first == 0x6F)
                            {
                                int token = ilReader.ReadInt32();
                                if ((token >> 24) == 0x2B)
                                {
                                    try
                                    {
                                        EntityHandle specHandle = MetadataTokens.EntityHandle(token);
                                        if (specHandle.Kind == HandleKind.MethodSpecification)
                                        {
                                            token = MetadataTokens.GetToken(reader.GetMethodSpecification((MethodSpecificationHandle)specHandle).Method);
                                        }
                                    }
                                    catch (ArgumentException) { token = 0; }
                                }
                                if (interestingTokens.TryGetValue(token, out byte flags))
                                {
                                    if ((flags & TokenFlagOptionSetter) != 0) { optionSetterCount++; }
                                    if ((flags & TokenFlagUseElevated) != 0) { containsUseElevated = true; }
                                    if ((flags & TokenFlagHostSetting) != 0) { containsHostSetting = true; }
                                    if ((flags & TokenFlagRegistryWrite) != 0) { containsLiteralRegistryWrite = true; }
                                }
                            }
                            else
                            {
                                ilReader.Offset += 4;
                            }
                            break;
                        }
                }
                count++;
            }

            return count;
        }

        private static void EvaluateMethod(MetadataReader reader, TypeNameProvider typeNameProvider, Dictionary<int, MethodReferenceInfo> methodCache, List<IlInstruction> instructions, StandaloneSignatureHandle localSignature, string methodName, Dictionary<string, MicaSetupOptionEvidence> assignments, MicaSetupManagedInfo result, bool reportBranchWarnings)
        {
            Dictionary<int, int> indexByOffset = new Dictionary<int, int>(instructions.Count);
            for (int i = 0; i < instructions.Count; i++) { indexByOffset[instructions[i].Offset] = i; }
            SymbolicValue[] locals = CreateLocals(reader, typeNameProvider, localSignature);
            List<SymbolicValue> stack = new List<SymbolicValue>();
            Dictionary<int, int> visits = new Dictionary<int, int>();
            int index = 0;
            int steps = 0;
            while (index >= 0 && index < instructions.Count && steps++ < Math.Max(4096, instructions.Count * 8))
            {
                IlInstruction instruction = instructions[index];
                visits.TryGetValue(instruction.Offset, out int visitCount);
                if (visitCount >= 8) { result.Warnings.Add("Stopped a cyclic or ambiguous IL path in " + methodName + "."); break; }
                visits[instruction.Offset] = visitCount + 1;
                int nextIndex = index + 1;

                switch (instruction.OpCode.Value)
                {
                    case 0x00: break; // nop
                    case 0x02: Push(stack, SymbolicValue.Unknown("arg0")); break;
                    case 0x03: Push(stack, SymbolicValue.Unknown("arg1")); break;
                    case 0x04: Push(stack, SymbolicValue.Unknown("arg2")); break;
                    case 0x05: Push(stack, SymbolicValue.Unknown("arg3")); break;
                    case 0x06: Push(stack, GetLocal(locals, 0)); break;
                    case 0x07: Push(stack, GetLocal(locals, 1)); break;
                    case 0x08: Push(stack, GetLocal(locals, 2)); break;
                    case 0x09: Push(stack, GetLocal(locals, 3)); break;
                    case 0x0A: SetLocal(locals, 0, Pop(stack)); break;
                    case 0x0B: SetLocal(locals, 1, Pop(stack)); break;
                    case 0x0C: SetLocal(locals, 2, Pop(stack)); break;
                    case 0x0D: SetLocal(locals, 3, Pop(stack)); break;
                    case 0x0E: Push(stack, SymbolicValue.Unknown("arg" + Convert.ToInt32(instruction.Operand))); break;
                    case 0x0F: Push(stack, SymbolicValue.Unknown("&arg" + Convert.ToInt32(instruction.Operand))); break;
                    case 0x10: Pop(stack); break;
                    case 0x11: Push(stack, GetLocal(locals, Convert.ToInt32(instruction.Operand))); break;
                    case 0x12:
                        {
                            int localIndex = Convert.ToInt32(instruction.Operand);
                            Push(stack, new SymbolicValue { Resolved = false, Expression = "&local" + localIndex, LocalAddress = localIndex });
                            break;
                        }
                    case 0x13: SetLocal(locals, Convert.ToInt32(instruction.Operand), Pop(stack)); break;
                    case 0x14: Push(stack, SymbolicValue.Constant(null)); break;
                    case 0x15: Push(stack, SymbolicValue.Constant(-1)); break;
                    case 0x16: Push(stack, SymbolicValue.Constant(0)); break;
                    case 0x17: Push(stack, SymbolicValue.Constant(1)); break;
                    case 0x18: Push(stack, SymbolicValue.Constant(2)); break;
                    case 0x19: Push(stack, SymbolicValue.Constant(3)); break;
                    case 0x1A: Push(stack, SymbolicValue.Constant(4)); break;
                    case 0x1B: Push(stack, SymbolicValue.Constant(5)); break;
                    case 0x1C: Push(stack, SymbolicValue.Constant(6)); break;
                    case 0x1D: Push(stack, SymbolicValue.Constant(7)); break;
                    case 0x1E: Push(stack, SymbolicValue.Constant(8)); break;
                    case 0x1F:
                    case 0x20: Push(stack, SymbolicValue.Constant(Convert.ToInt32(instruction.Operand))); break;
                    case 0x21: Push(stack, SymbolicValue.Constant(Convert.ToInt64(instruction.Operand))); break;
                    case 0x22: Push(stack, SymbolicValue.Constant(Convert.ToSingle(instruction.Operand))); break;
                    case 0x23: Push(stack, SymbolicValue.Constant(Convert.ToDouble(instruction.Operand))); break;
                    case 0x25: Push(stack, stack.Count == 0 ? SymbolicValue.Unknown("dup") : stack[stack.Count - 1].Clone()); break;
                    case 0x26: Pop(stack); break;
                    case 0x2A: return;
                    case 0x2B:
                    case 0x38: nextIndex = GetBranchIndex(indexByOffset, Convert.ToInt32(instruction.Operand), nextIndex); break;
                    case 0x2C:
                    case 0x39:
                    case 0x2D:
                    case 0x3A:
                        {
                            SymbolicValue condition = Pop(stack);
                            bool? truth = ToBoolean(condition);
                            bool branchOnTrue = instruction.OpCode.Value == 0x2D || instruction.OpCode.Value == 0x3A;
                            if (truth.HasValue && truth.Value == branchOnTrue) { nextIndex = GetBranchIndex(indexByOffset, Convert.ToInt32(instruction.Operand), nextIndex); }
                            else if (!truth.HasValue && reportBranchWarnings) { result.Warnings.Add("An unresolved branch in " + methodName + " may hide conditional MicaSetup option values."); }
                            break;
                        }
                    case 0x28:
                    case 0x6F: EvaluateCall(reader, typeNameProvider, methodCache, (int)instruction.Operand, false, instruction.Offset, methodName, stack, assignments, result); break;
                    case 0x72:
                        {
                            string value = reader.GetUserString(MetadataTokens.UserStringHandle((int)instruction.Operand));
                            Push(stack, SymbolicValue.Constant(value, QuoteExpressionString(value)));
                            break;
                        }
                    case 0x73: EvaluateCall(reader, typeNameProvider, methodCache, (int)instruction.Operand, true, instruction.Offset, methodName, stack, assignments, result); break;
                    case 0x8D:
                        {
                            SymbolicValue length = Pop(stack);
                            Push(stack, length.Resolved && length.Value is int ? SymbolicValue.Array((int)length.Value) : SymbolicValue.Unknown("array"));
                            break;
                        }
                    case 0x8C: // box preserves the literal value needed by Registry.SetValue(object)
                        {
                            SymbolicValue value = Pop(stack);
                            Push(stack, value);
                            break;
                        }
                    case 0xA2:
                        {
                            // C# emits dup/index/value/stelem.ref for string-array and collection-expression
                            // initializers. The duplicate left on the stack shares this bounded symbolic array.
                            SymbolicValue element = Pop(stack);
                            SymbolicValue elementIndex = Pop(stack);
                            SymbolicValue array = Pop(stack);
                            if (array.Value is SymbolicArray symbolicArray && elementIndex.Resolved && elementIndex.Value is int integer && integer >= 0 && integer < symbolicArray.Items.Length)
                            {
                                symbolicArray.Items[integer] = element.Clone();
                                array.Resolved = symbolicArray.IsResolved;
                            }
                            break;
                        }
                    default:
                        if (instruction.OpCode.Value == unchecked((short)0xFE15))
                        {
                            SymbolicValue address = Pop(stack);
                            if (address.LocalAddress >= 0) { SetLocal(locals, address.LocalAddress, SymbolicValue.Constant(null)); }
                        }
                        else { ApplyGenericStackBehaviour(instruction.OpCode, stack); }
                        break;
                }
                index = nextIndex;
            }
        }

        private static void EvaluateCall(MetadataReader reader, TypeNameProvider typeNameProvider, Dictionary<int, MethodReferenceInfo> methodCache, int token, bool isNewObject, int ilOffset, string containingMethod, List<SymbolicValue> stack, Dictionary<string, MicaSetupOptionEvidence> assignments, MicaSetupManagedInfo result)
        {
            MethodReferenceInfo method = ResolveMethodCached(reader, typeNameProvider, methodCache, token);
            if (method == null) { Push(stack, SymbolicValue.Unknown("call")); return; }
            SymbolicValue[] arguments = new SymbolicValue[method.ParameterCount];
            for (int i = method.ParameterCount - 1; i >= 0; i--) { arguments[i] = Pop(stack); }
            SymbolicValue instance = method.IsInstance && !isNewObject ? Pop(stack) : null;

            if (IsMicaSetupConfigurationType(method.DeclaringType) && method.Name.StartsWith("set_", StringComparison.Ordinal) && arguments.Length == 1)
            {
                string propertyName = NormalizeConfigurationProperty(method.DeclaringType, method.Name.Substring(4));
                SymbolicValue value = CoerceValue(arguments[0], method.ParameterTypes.Length == 0 ? string.Empty : method.ParameterTypes[0]);
                assignments[propertyName] = new MicaSetupOptionEvidence
                {
                    Name = propertyName,
                    Value = value.Resolved ? value.Value : null,
                    IsResolved = value.Resolved,
                    Expression = value.Expression,
                    Method = containingMethod,
                    IlOffset = ilOffset,
                    ArrayLength = value.ArrayLength
                };
                return;
            }

            // MakeMica emits CloseApplicationInfo arrays as ordinary object initializers. Track only
            // this source-defined DTO and literal setters; arbitrary target objects remain unknown.
            if (instance != null && instance.Value is SymbolicObject symbolicObject &&
                symbolicObject.TypeName == method.DeclaringType && method.Name.StartsWith("set_", StringComparison.Ordinal) && arguments.Length == 1)
            {
                SymbolicValue value = CoerceValue(arguments[0], method.ParameterTypes.Length == 0 ? string.Empty : method.ParameterTypes[0]);
                symbolicObject.Properties[method.Name.Substring(4)] = value.Clone();
                instance.Resolved = symbolicObject.IsResolved;
                return;
            }

            if (IsMicaSetupConfigurationType(method.DeclaringType) && method.Name.StartsWith("get_", StringComparison.Ordinal))
            {
                string propertyName = NormalizeConfigurationProperty(method.DeclaringType, method.Name.Substring(4));
                if (assignments.TryGetValue(propertyName, out MicaSetupOptionEvidence evidence) && evidence.IsResolved)
                {
                    Push(stack, SymbolicValue.Constant(evidence.Value, "option." + propertyName));
                }
                else { Push(stack, SymbolicValue.Unknown("option." + propertyName)); }
                return;
            }

            if (method.Name == "UseElevated" && method.DeclaringType.StartsWith("MicaSetup.", StringComparison.Ordinal))
            {
                SymbolicValue requested = arguments.Length > 1 ? arguments[arguments.Length - 1] : SymbolicValue.Constant(1);
                bool? value = ToBoolean(requested);
                if (requested.Resolved && requested.Value == null) { result.UseElevated = null; }
                else if (value.HasValue) { result.UseElevated = value.Value; }
                else { result.Warnings.Add("The MicaSetup UseElevated argument could not be resolved statically."); }
            }

            if (method.Name == "UseTempPathFork" && method.DeclaringType.StartsWith("MicaSetup.", StringComparison.Ordinal))
            {
                // Extension-method argument zero is the host builder. Older releases expose no
                // Boolean parameter and therefore mean enabled; newer releases append the flag.
                SymbolicValue requested = arguments.Length > 1 ? arguments[arguments.Length - 1] : SymbolicValue.Constant(1);
                bool? value = ToBoolean(requested);
                if (value.HasValue) { result.UseTempPathFork = value.Value; }
                else { result.Warnings.Add("The MicaSetup UseTempPathFork argument could not be resolved statically."); }
            }

            if (method.Name == "UseSingleInstance" && method.DeclaringType.StartsWith("MicaSetup.", StringComparison.Ordinal) && arguments.Length > 0)
            {
                // The source-defined extension signature is (builder, instanceName, callback).
                // A one-argument static test/fork still places the name at argument zero.
                SymbolicValue requested = arguments.Length > 1 ? arguments[1] : arguments[0];
                if (requested.Resolved && requested.Value is string) { result.SingleInstanceMutex = (string)requested.Value; }
                else { result.Warnings.Add("The MicaSetup UseSingleInstance name could not be resolved statically."); }
            }

            // MicaSetup forks can add arbitrary C# around the generated host builder. Preserve only direct,
            // fully literal Registry.SetValue calls; RegistryKey instances and computed expressions remain
            // unresolved because following arbitrary object state would turn this bounded evaluator into a CLR.
            if (method.DeclaringType == "Microsoft.Win32.Registry" && method.Name == "SetValue" && arguments.Length >= 3)
            {
                bool resolved = arguments[0].Resolved && arguments[0].Value is string && arguments[1].Resolved &&
                    (arguments[1].Value == null || arguments[1].Value is string) && arguments[2].Resolved;
                int? valueKind = null;
                if (arguments.Length >= 4 && arguments[3].Resolved)
                {
                    try { valueKind = Convert.ToInt32(arguments[3].Value); }
                    catch (Exception) { resolved = false; }
                }
                result.RegistryWrites.Add(new MicaSetupRegistryWriteEvidence
                {
                    Key = resolved ? (string)arguments[0].Value : string.Empty,
                    Name = resolved ? (arguments[1].Value == null ? string.Empty : (string)arguments[1].Value) : string.Empty,
                    Value = resolved ? arguments[2].Value : null,
                    ValueKind = valueKind,
                    IsResolved = resolved,
                    Method = containingMethod,
                    IlOffset = ilOffset
                });
                if (!resolved) { result.Warnings.Add("A custom Registry.SetValue call in " + containingMethod + " could not be resolved statically."); }
            }

            SymbolicValue returnValue = EvaluateKnownReturn(method, arguments, isNewObject);
            if (isNewObject || !IsVoid(method.ReturnType)) { Push(stack, returnValue); }
        }

        private static bool IsMicaSetupConfigurationType(string typeName)
        {
            return typeName == "MicaSetup.Option" || typeName == "MicaSetup.Core.Option" || typeName == "MicaSetup.Core.Pack";
        }

        private static string NormalizeConfigurationProperty(string typeName, string propertyName)
        {
            // MicaSetup 1.1 shipped this misspelling in both Option and generated hosts. Treat it
            // as the later corrected property so historical autorun evidence is not discarded.
            if (propertyName == "IsCrateAsAutoRun") { return "IsCreateAsAutoRun"; }
            if (typeName != "MicaSetup.Core.Pack") { return propertyName; }
            switch (propertyName)
            {
                case "Uninst": return "IsUninst";
                case "CreateUninst": return "IsCreateUninst";
                case "DesktopShortcut": return "IsCreateDesktopShortcut";
                case "RegistryKeys": return "IsCreateRegistryKeys";
                case "AutoRun": return "IsCreateAsAutoRun";
                case "FolderPickerPreferClassic": return "UseFolderPickerPreferClassic";
                case "InstallPathPreferX86": return "UseInstallPathPreferX86";
                case "RegistryPreferX86": return "IsUseRegistryPreferX86";
                case "AllowFullFolderSecurity": return "IsAllowFullFolderSecurity";
                default: return propertyName;
            }
        }

        private static SymbolicValue EvaluateKnownReturn(MethodReferenceInfo method, SymbolicValue[] arguments, bool isNewObject)
        {
            string callExpression = DescribeCall(method, arguments);
            if (method.DeclaringType == "System.String" && method.Name == "Concat")
            {
                List<SymbolicValue> values = FlattenStringArguments(arguments);
                if (values.All(value => value.FullyResolved))
                {
                    return SymbolicValue.Constant(string.Concat(values.Select(value => value.Value == null ? string.Empty : Convert.ToString(value.Value))), callExpression);
                }
                return SymbolicValue.Unknown(callExpression);
            }
            if (method.DeclaringType == "System.String" && method.Name == "Format" && arguments.Length > 0 && arguments[0].Resolved && arguments[0].Value is string)
            {
                if (!arguments.Skip(1).All(value => value.FullyResolved)) { return SymbolicValue.Unknown(callExpression); }
                try
                {
                    object[] formatArguments = arguments.Skip(1).Select(value => value.Value).ToArray();
                    return SymbolicValue.Constant(string.Format((string)arguments[0].Value, formatArguments), callExpression);
                }
                catch (FormatException) { return SymbolicValue.Unknown(callExpression); }
            }
            if (method.DeclaringType.StartsWith("System.Array", StringComparison.Ordinal) && method.Name == "Empty") { return SymbolicValue.Array(0); }
            if (isNewObject && method.DeclaringType == "MicaSetup.Helper.CloseApplicationInfo" && arguments.Length == 0)
            {
                return SymbolicValue.Object(method.DeclaringType);
            }
            if (isNewObject) { return SymbolicValue.Unknown("new " + method.DeclaringType); }
            if (!IsVoid(method.ReturnType)) { return SymbolicValue.Unknown(callExpression); }
            return SymbolicValue.Unknown("void");
        }

        private static List<SymbolicValue> FlattenStringArguments(SymbolicValue[] arguments)
        {
            List<SymbolicValue> values = new List<SymbolicValue>();
            foreach (SymbolicValue argument in arguments)
            {
                if (argument != null && argument.Value is SymbolicArray array)
                {
                    values.AddRange(array.Items.Select(item => item ?? SymbolicValue.Unknown("unset")));
                }
                else { values.Add(argument ?? SymbolicValue.Unknown("missing")); }
            }
            return values;
        }

        private static string DescribeCall(MethodReferenceInfo method, SymbolicValue[] arguments)
        {
            return method.DeclaringType + "." + method.Name + "(" + string.Join(", ", arguments.Select(DescribeValue)) + ")";
        }

        private static string DescribeValue(SymbolicValue value)
        {
            if (value == null) { return "missing"; }
            if (value.Value is SymbolicArray array)
            {
                return "[" + string.Join(", ", array.Items.Select(item => item == null ? "unset" : DescribeValue(item))) + "]";
            }
            return string.IsNullOrWhiteSpace(value.Expression) ? "unknown" : value.Expression;
        }

        private static string QuoteExpressionString(string value)
        {
            if (value == null) { return "null"; }
            return "\"" + value.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\r", "\\r").Replace("\n", "\\n") + "\"";
        }

        private static void ReadWpfResources(Stream stream, PEReader peReader, MetadataReader reader, MicaSetupManagedInfo result, int maximumResources)
        {
            ManifestResourceHandle[] embeddedWpfResources = reader.ManifestResources
                .Where(handle =>
                {
                    ManifestResource resource = reader.GetManifestResource(handle);
                    return resource.Implementation.IsNil && reader.GetString(resource.Name).EndsWith(".g.resources", StringComparison.OrdinalIgnoreCase);
                })
                .ToArray();
            if (embeddedWpfResources.Length == 0) { return; }

            DirectoryEntry directory = peReader.PEHeaders.CorHeader.ResourcesDirectory;
            if (directory.RelativeVirtualAddress == 0 || directory.Size == 0)
            {
                throw new InvalidDataException("The CLR metadata references WPF resources but the managed resource directory is absent.");
            }
            long resourceDirectoryOffset = RvaToFileOffset(peReader.PEHeaders, directory.RelativeVirtualAddress);
            int parsedResourceCount = 0;
            foreach (ManifestResourceHandle handle in embeddedWpfResources)
            {
                ManifestResource resource = reader.GetManifestResource(handle);
                string name = reader.GetString(resource.Name);
                long lengthOffset = CheckedRange(resourceDirectoryOffset, resource.Offset, 4, stream.Length);
                stream.Position = lengthOffset;
                uint length = ReadUInt32(stream);
                long dataOffset = checked(lengthOffset + 4);
                ValidateRange(dataOffset, length, stream.Length);
                ParseResourceFile(stream, dataOffset, length, name, result.Resources, ref parsedResourceCount, maximumResources);
            }
            if (result.Resources.Any(resource => resource.Name.Equals("resources/setups/publish.7z", StringComparison.OrdinalIgnoreCase)))
            {
                result.Evidence.Add("WPF ResourceTypeCode.Stream resources/setups/publish.7z");
            }
        }

        private static void ParseResourceFile(Stream stream, long resourceOffset, long resourceLength, string containerName, List<MicaSetupResourceEntry> output, ref int parsedResourceCount, int maximumResources)
        {
            long end = checked(resourceOffset + resourceLength);
            stream.Position = resourceOffset;
            if (ReadUInt32(stream) != ResourceManagerMagic) { throw new InvalidDataException("The WPF .resources magic is invalid."); }
            int headerVersion = ReadInt32(stream);
            int bytesToSkip = ReadInt32(stream);
            if (headerVersion < 1 || bytesToSkip < 0) { throw new InvalidDataException("The WPF .resources manager header is invalid."); }
            long runtimeHeaderOffset = checked(stream.Position + bytesToSkip);
            ValidateRange(runtimeHeaderOffset, 12, end);
            stream.Position = runtimeHeaderOffset;
            int runtimeVersion = ReadInt32(stream);
            int resourceCount = ReadInt32(stream);
            int typeCount = ReadInt32(stream);
            if ((runtimeVersion != 1 && runtimeVersion != 2) || resourceCount < 0 || typeCount < 0 || resourceCount > maximumResources || typeCount > maximumResources)
            {
                throw new InvalidDataException("The WPF .resources runtime header is unsupported or exceeds parser limits.");
            }
            if (parsedResourceCount + resourceCount > maximumResources) { throw new InvalidDataException("The aggregate WPF resource count exceeds the configured parser limit."); }
            string[] typeNames = new string[typeCount];
            for (int i = 0; i < typeCount; i++) { typeNames[i] = ReadBinaryString(stream, end, 32768); }
            // ResourceReader aligns within the embedded .resources stream, not the containing PE.
            stream.Position = checked(resourceOffset + Align(stream.Position - resourceOffset, 8));
            ValidateRange(stream.Position, checked(resourceCount * 8L + 4), end);
            stream.Position += resourceCount * 4L; // name hashes are not needed for bounded enumeration
            int[] namePositions = new int[resourceCount];
            for (int i = 0; i < resourceCount; i++) { namePositions[i] = ReadInt32(stream); }
            int dataSectionRelativeOffset = ReadInt32(stream);
            long nameSectionOffset = stream.Position;
            long dataSectionOffset = checked(resourceOffset + dataSectionRelativeOffset);
            ValidateRange(dataSectionOffset, 0, end);

            for (int i = 0; i < resourceCount; i++)
            {
                if (namePositions[i] < 0) { throw new InvalidDataException("A WPF resource name position is negative."); }
                long nameOffset = checked(nameSectionOffset + namePositions[i]);
                ValidateRange(nameOffset, 1, dataSectionOffset);
                stream.Position = nameOffset;
                string name = ReadResourceName(stream, dataSectionOffset, 32768);
                int dataPosition = ReadInt32(stream);
                if (dataPosition < 0) { throw new InvalidDataException("A WPF resource data position is negative."); }
                long recordOffset = checked(dataSectionOffset + dataPosition);
                ValidateRange(recordOffset, 1, end);
                stream.Position = recordOffset;
                int encodedType = Read7BitEncodedInt(stream, end);
                int typeCode = encodedType;
                string typeName = string.Empty;
                if (runtimeVersion == 1 && encodedType >= 0)
                {
                    if (encodedType >= typeNames.Length) { throw new InvalidDataException("A v1 WPF resource type index is outside the declared type table."); }
                    typeName = typeNames[encodedType];
                    typeCode = GetLegacyResourceTypeCode(typeName);
                }
                else if (runtimeVersion == 1)
                {
                    typeCode = 0;
                }
                if (typeCode >= ResourceTypeStartOfUserTypes)
                {
                    int typeIndex = typeCode - ResourceTypeStartOfUserTypes;
                    if (runtimeVersion == 2 && typeIndex >= 0 && typeIndex < typeNames.Length) { typeName = typeNames[typeIndex]; }
                    output.Add(new MicaSetupResourceEntry { ContainerName = containerName, Name = name, TypeCode = typeCode, TypeName = typeName, Offset = stream.Position, Length = 0 });
                    parsedResourceCount++;
                    continue;
                }

                MicaSetupResourceEntry entry = new MicaSetupResourceEntry { ContainerName = containerName, Name = name, TypeCode = typeCode, TypeName = typeName };
                if (typeCode == ResourceTypeStream || typeCode == ResourceTypeByteArray)
                {
                    int length = ReadInt32(stream);
                    if (length < 0) { throw new InvalidDataException("A WPF stream resource has a negative length."); }
                    entry.Offset = stream.Position;
                    entry.Length = length;
                    ValidateRange(entry.Offset, entry.Length, end);
                }
                else if (typeCode == ResourceTypeString)
                {
                    long valueOffset = stream.Position;
                    string value = ReadBinaryString(stream, end, 1048576);
                    entry.Offset = valueOffset;
                    entry.Length = stream.Position - valueOffset;
                    entry.Value = value;
                }
                else
                {
                    ReadPrimitiveResource(stream, end, typeCode, entry, runtimeVersion == 1);
                }
                output.Add(entry);
                parsedResourceCount++;
            }
        }

        private static int GetLegacyResourceTypeCode(string assemblyQualifiedTypeName)
        {
            string typeName = assemblyQualifiedTypeName == null ? string.Empty : assemblyQualifiedTypeName.Split(',')[0].Trim();
            switch (typeName)
            {
                case "System.String": return 1;
                case "System.Boolean": return 2;
                case "System.Char": return 3;
                case "System.Byte": return 4;
                case "System.SByte": return 5;
                case "System.Int16": return 6;
                case "System.UInt16": return 7;
                case "System.Int32": return 8;
                case "System.UInt32": return 9;
                case "System.Int64": return 10;
                case "System.UInt64": return 11;
                case "System.Single": return 12;
                case "System.Double": return 13;
                case "System.Decimal": return 14;
                case "System.DateTime": return 15;
                case "System.TimeSpan": return 16;
                default: return ResourceTypeStartOfUserTypes;
            }
        }

        private static void ReadPrimitiveResource(Stream stream, long end, int typeCode, MicaSetupResourceEntry entry, bool legacyDateTime)
        {
            entry.Offset = stream.Position;
            int fixedLength = typeCode == 2 || typeCode == 4 || typeCode == 5 ? 1 :
                (typeCode == 3 || typeCode == 6 || typeCode == 7 ? 2 :
                (typeCode == 8 || typeCode == 9 || typeCode == 12 ? 4 :
                (typeCode == 10 || typeCode == 11 || typeCode == 13 || typeCode == 15 || typeCode == 16 ? 8 :
                (typeCode == 14 ? 16 : 0))));
            if (fixedLength > 0) { ValidateRange(stream.Position, fixedLength, end); }
            switch (typeCode)
            {
                case 0: entry.Value = null; entry.Length = 0; return;
                case 2: entry.Value = ReadByte(stream) != 0; entry.Length = 1; return;
                case 3: entry.Value = (char)ReadUInt16(stream); entry.Length = 2; return;
                case 4: entry.Value = ReadByte(stream); entry.Length = 1; return;
                case 5: entry.Value = unchecked((sbyte)ReadByte(stream)); entry.Length = 1; return;
                case 6: entry.Value = ReadInt16(stream); entry.Length = 2; return;
                case 7: entry.Value = ReadUInt16(stream); entry.Length = 2; return;
                case 8: entry.Value = ReadInt32(stream); entry.Length = 4; return;
                case 9: entry.Value = ReadUInt32(stream); entry.Length = 4; return;
                case 10: entry.Value = ReadInt64(stream); entry.Length = 8; return;
                case 11: entry.Value = ReadUInt64(stream); entry.Length = 8; return;
                case 12: entry.Value = BitConverter.Int32BitsToSingle(ReadInt32(stream)); entry.Length = 4; return;
                case 13: entry.Value = BitConverter.Int64BitsToDouble(ReadInt64(stream)); entry.Length = 8; return;
                case 14:
                    entry.Value = new decimal(new[] { ReadInt32(stream), ReadInt32(stream), ReadInt32(stream), ReadInt32(stream) });
                    entry.Length = 16;
                    return;
                case 15:
                    long dateTimeValue = ReadInt64(stream);
                    entry.Value = legacyDateTime ? new DateTime(dateTimeValue) : DateTime.FromBinary(dateTimeValue);
                    entry.Length = 8;
                    return;
                case 16: entry.Value = TimeSpan.FromTicks(ReadInt64(stream)); entry.Length = 8; return;
                default:
                    entry.Length = 0;
                    return;
            }
        }

        internal static string GetTypeName(MetadataReader reader, EntityHandle handle)
        {
            if (handle.Kind == HandleKind.TypeDefinition)
            {
                TypeDefinition type = reader.GetTypeDefinition((TypeDefinitionHandle)handle);
                string ns = reader.GetString(type.Namespace);
                string name = reader.GetString(type.Name);
                return string.IsNullOrEmpty(ns) ? name : ns + "." + name;
            }
            if (handle.Kind == HandleKind.TypeReference)
            {
                TypeReference type = reader.GetTypeReference((TypeReferenceHandle)handle);
                string ns = reader.GetString(type.Namespace);
                string name = reader.GetString(type.Name);
                return string.IsNullOrEmpty(ns) ? name : ns + "." + name;
            }
            if (handle.Kind == HandleKind.TypeSpecification) { return reader.GetTypeSpecification((TypeSpecificationHandle)handle).DecodeSignature(new TypeNameProvider(reader), null); }
            return string.Empty;
        }

        private static MethodReferenceInfo ResolveMethodCached(MetadataReader reader, TypeNameProvider provider, Dictionary<int, MethodReferenceInfo> cache, int token)
        {
            if (cache.TryGetValue(token, out MethodReferenceInfo cached)) { return cached; }
            MethodReferenceInfo resolved = ResolveMethod(reader, provider, token);
            cache[token] = resolved;
            return resolved;
        }

        private static MethodReferenceInfo ResolveMethod(MetadataReader reader, TypeNameProvider provider, int token)
        {
            EntityHandle handle;
            try { handle = MetadataTokens.EntityHandle(token); }
            catch (ArgumentException) { return null; }
            if (handle.Kind == HandleKind.MethodSpecification) { handle = reader.GetMethodSpecification((MethodSpecificationHandle)handle).Method; }
            if (handle.Kind == HandleKind.MethodDefinition)
            {
                MethodDefinition method = reader.GetMethodDefinition((MethodDefinitionHandle)handle);
                MethodSignature<string> signature = method.DecodeSignature(provider, null);
                return new MethodReferenceInfo
                {
                    DeclaringType = GetTypeName(reader, method.GetDeclaringType()),
                    Name = reader.GetString(method.Name),
                    ParameterCount = signature.ParameterTypes.Length,
                    IsInstance = signature.Header.IsInstance,
                    ReturnType = signature.ReturnType,
                    ParameterTypes = signature.ParameterTypes.ToArray()
                };
            }
            if (handle.Kind == HandleKind.MemberReference)
            {
                MemberReference member = reader.GetMemberReference((MemberReferenceHandle)handle);
                MethodSignature<string> signature;
                try { signature = member.DecodeMethodSignature(provider, null); }
                catch (BadImageFormatException) { return null; }
                return new MethodReferenceInfo
                {
                    DeclaringType = GetTypeName(reader, member.Parent),
                    Name = reader.GetString(member.Name),
                    ParameterCount = signature.ParameterTypes.Length,
                    IsInstance = signature.Header.IsInstance,
                    ReturnType = signature.ReturnType,
                    ParameterTypes = signature.ParameterTypes.ToArray()
                };
            }
            return null;
        }

        private static string GetAttributeTypeName(MetadataReader reader, EntityHandle constructor)
        {
            if (constructor.Kind == HandleKind.MethodDefinition) { return GetTypeName(reader, reader.GetMethodDefinition((MethodDefinitionHandle)constructor).GetDeclaringType()); }
            if (constructor.Kind == HandleKind.MemberReference) { return GetTypeName(reader, reader.GetMemberReference((MemberReferenceHandle)constructor).Parent); }
            return string.Empty;
        }

        private static string ReadSingleStringAttribute(MetadataReader reader, CustomAttribute attribute)
        {
            BlobReader blob = reader.GetBlobReader(attribute.Value);
            if (blob.RemainingBytes < 2 || blob.ReadUInt16() != 1) { return null; }
            if (blob.RemainingBytes == 0) { return null; }
            byte first = blob.ReadByte();
            if (first == 0xFF) { return null; }
            int length;
            if ((first & 0x80) == 0) { length = first; }
            else if ((first & 0xC0) == 0x80)
            {
                if (blob.RemainingBytes < 1) { return null; }
                length = ((first & 0x3F) << 8) | blob.ReadByte();
            }
            else
            {
                if (blob.RemainingBytes < 3) { return null; }
                length = ((first & 0x1F) << 24) | (blob.ReadByte() << 16) | (blob.ReadByte() << 8) | blob.ReadByte();
            }
            if (length < 0 || length > blob.RemainingBytes) { return null; }
            return blob.ReadUTF8(length);
        }

        private static List<IlInstruction> DecodeInstructions(BlobReader ilReader)
        {
            List<IlInstruction> instructions = new List<IlInstruction>();
            while (ilReader.RemainingBytes > 0)
            {
                int instructionOffset = ilReader.Offset;
                byte first = ilReader.ReadByte();
                OpCode opCode;
                if (first == 0xFE)
                {
                    if (ilReader.RemainingBytes == 0) { throw new InvalidDataException("A CLR instruction prefix is truncated."); }
                    byte second = ilReader.ReadByte();
                    if (!TwoByteValid[second]) { throw new InvalidDataException("Unknown CLR opcode 0xFE" + second.ToString("X2") + "."); }
                    opCode = TwoByteOpCodes[second];
                }
                else
                {
                    if (!SingleByteValid[first]) { throw new InvalidDataException("Unknown CLR opcode 0x" + first.ToString("X4") + "."); }
                    opCode = SingleByteOpCodes[first];
                }
                object operand = null;
                switch (opCode.OperandType)
                {
                    case OperandType.InlineNone: break;
                    case OperandType.ShortInlineI:
                        if (ilReader.RemainingBytes < 1) { throw new EndOfStreamException("A CLR instruction is truncated."); }
                        operand = ilReader.ReadSByte();
                        break;
                    case OperandType.InlineI:
                        if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        operand = ilReader.ReadInt32();
                        break;
                    case OperandType.InlineI8:
                        if (ilReader.RemainingBytes < 8) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        operand = ilReader.ReadInt64();
                        break;
                    case OperandType.ShortInlineR:
                        if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        operand = ilReader.ReadSingle();
                        break;
                    case OperandType.InlineR:
                        if (ilReader.RemainingBytes < 8) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        operand = ilReader.ReadDouble();
                        break;
                    case OperandType.ShortInlineVar:
                        if (ilReader.RemainingBytes < 1) { throw new EndOfStreamException("A CLR instruction is truncated."); }
                        operand = (int)ilReader.ReadByte();
                        break;
                    case OperandType.InlineVar:
                        if (ilReader.RemainingBytes < 2) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        operand = (int)ilReader.ReadUInt16();
                        break;
                    case OperandType.ShortInlineBrTarget:
                        if (ilReader.RemainingBytes < 1) { throw new EndOfStreamException("A CLR instruction is truncated."); }
                        { sbyte delta = ilReader.ReadSByte(); operand = ilReader.Offset + delta; break; }
                    case OperandType.InlineBrTarget:
                        if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        { int delta = ilReader.ReadInt32(); operand = ilReader.Offset + delta; break; }
                    case OperandType.InlineSwitch:
                        {
                            if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                            int count = ilReader.ReadInt32();
                            if (count < 0 || count > 65536) { throw new InvalidDataException("A CLR switch table exceeds parser limits."); }
                            if ((long)count * 4L > ilReader.RemainingBytes) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                            int baseOffset = checked(ilReader.Offset + count * 4);
                            int[] targets = new int[count];
                            for (int i = 0; i < count; i++) { targets[i] = checked(baseOffset + ilReader.ReadInt32()); }
                            operand = targets;
                            break;
                        }
                    default:
                        if (ilReader.RemainingBytes < 4) { throw new EndOfStreamException("A CLR instruction operand is truncated."); }
                        operand = ilReader.ReadInt32();
                        break;
                }
                instructions.Add(new IlInstruction { Offset = instructionOffset, OpCode = opCode, Operand = operand, NextOffset = ilReader.Offset });
            }
            return instructions;
        }

        private static SymbolicValue[] CreateLocals(MetadataReader reader, TypeNameProvider provider, StandaloneSignatureHandle handle)
        {
            if (handle.IsNil) { return Array.Empty<SymbolicValue>(); }
            try
            {
                int count = reader.GetStandaloneSignature(handle).DecodeLocalSignature(provider, null).Length;
                SymbolicValue[] locals = new SymbolicValue[count];
                for (int i = 0; i < count; i++) { locals[i] = SymbolicValue.Unknown("local" + i); }
                return locals;
            }
            catch (BadImageFormatException) { return Array.Empty<SymbolicValue>(); }
        }

        private static SymbolicValue CoerceValue(SymbolicValue value, string parameterType)
        {
            if (value.Value is SymbolicArray symbolicArray)
            {
                if (!symbolicArray.IsResolved) { return value; }
                object[] items = symbolicArray.Items.Select(ToPublicValue).ToArray();
                SymbolicValue resolvedArray;
                if (parameterType == "System.String[]")
                {
                    if (items.Any(item => item != null && !(item is string))) { return value; }
                    resolvedArray = SymbolicValue.Constant(items.Select(item => (string)item).ToArray(), value.Expression);
                }
                else
                {
                    resolvedArray = SymbolicValue.Constant(items, value.Expression);
                }
                resolvedArray.ArrayLength = symbolicArray.Items.Length;
                return resolvedArray;
            }
            if (!value.Resolved) { return value; }
            if ((parameterType == "System.Boolean" || parameterType.Contains("Boolean")) && value.Value is int integer)
            {
                return SymbolicValue.Constant(integer != 0, value.Expression);
            }
            return value;
        }

        private static object ToPublicValue(SymbolicValue value)
        {
            if (value == null || !value.FullyResolved) { return null; }
            if (value.Value is SymbolicObject symbolicObject)
            {
                Dictionary<string, object> properties = new Dictionary<string, object>(StringComparer.Ordinal);
                foreach (KeyValuePair<string, SymbolicValue> property in symbolicObject.Properties)
                {
                    properties[property.Key] = ToPublicValue(property.Value);
                }
                return properties;
            }
            if (value.Value is SymbolicArray symbolicArray)
            {
                return symbolicArray.Items.Select(ToPublicValue).ToArray();
            }
            return value.Value;
        }

        private static bool? ToBoolean(SymbolicValue value)
        {
            if (!value.Resolved) { return null; }
            if (value.Value == null) { return false; }
            if (value.Value is bool boolean) { return boolean; }
            if (value.Value is int integer) { return integer != 0; }
            if (value.Value is long longInteger) { return longInteger != 0; }
            if (value.Value is string text) { return text.Length != 0; }
            return null;
        }

        private static void ApplyGenericStackBehaviour(OpCode opCode, List<SymbolicValue> stack)
        {
            int popCount = GetFixedStackCount(opCode.StackBehaviourPop);
            for (int i = 0; i < popCount; i++) { Pop(stack); }
            int pushCount = GetFixedStackCount(opCode.StackBehaviourPush);
            for (int i = 0; i < pushCount; i++) { Push(stack, SymbolicValue.Unknown(opCode.Name)); }
        }

        private static int GetFixedStackCount(StackBehaviour behaviour)
        {
            switch (behaviour)
            {
                case StackBehaviour.Pop0:
                case StackBehaviour.Push0: return 0;
                case StackBehaviour.Pop1:
                case StackBehaviour.Popi:
                case StackBehaviour.Popref:
                case StackBehaviour.Push1:
                case StackBehaviour.Pushi:
                case StackBehaviour.Pushi8:
                case StackBehaviour.Pushr4:
                case StackBehaviour.Pushr8:
                case StackBehaviour.Pushref: return 1;
                case StackBehaviour.Pop1_pop1:
                case StackBehaviour.Popi_pop1:
                case StackBehaviour.Popi_popi:
                case StackBehaviour.Popi_popi8:
                case StackBehaviour.Popi_popr4:
                case StackBehaviour.Popi_popr8:
                case StackBehaviour.Popref_pop1:
                case StackBehaviour.Popref_popi: return 2;
                case StackBehaviour.Popi_popi_popi:
                case StackBehaviour.Popref_popi_popi:
                case StackBehaviour.Popref_popi_popi8:
                case StackBehaviour.Popref_popi_popr4:
                case StackBehaviour.Popref_popi_popr8:
                case StackBehaviour.Popref_popi_popref: return 3;
                default: return 0;
            }
        }

        private static int GetBranchIndex(Dictionary<int, int> indexByOffset, int target, int fallback)
        {
            return indexByOffset.TryGetValue(target, out int index) ? index : fallback;
        }

        private static SymbolicValue Pop(List<SymbolicValue> stack)
        {
            if (stack.Count == 0) { return SymbolicValue.Unknown("stack-underflow"); }
            int index = stack.Count - 1;
            SymbolicValue value = stack[index];
            stack.RemoveAt(index);
            return value;
        }

        private static void Push(List<SymbolicValue> stack, SymbolicValue value) { stack.Add(value ?? SymbolicValue.Unknown("null-value")); }
        private static SymbolicValue GetLocal(SymbolicValue[] locals, int index) { return index >= 0 && index < locals.Length ? locals[index].Clone() : SymbolicValue.Unknown("local" + index); }
        private static void SetLocal(SymbolicValue[] locals, int index, SymbolicValue value) { if (index >= 0 && index < locals.Length) { locals[index] = value.Clone(); } }
        private static bool IsVoid(string typeName) { return typeName == "System.Void"; }

        private static long RvaToFileOffset(PEHeaders headers, int rva)
        {
            foreach (SectionHeader section in headers.SectionHeaders)
            {
                int span = Math.Max(section.VirtualSize, section.SizeOfRawData);
                if (rva >= section.VirtualAddress && rva < section.VirtualAddress + span) { return checked((long)section.PointerToRawData + rva - section.VirtualAddress); }
            }
            throw new InvalidDataException("The CLR resource directory RVA is outside the PE section table.");
        }

        private static long CheckedRange(long baseOffset, long relativeOffset, long length, long end)
        {
            long offset = checked(baseOffset + relativeOffset);
            ValidateRange(offset, length, end);
            return offset;
        }

        private static void ValidateRange(long offset, long length, long end)
        {
            if (offset < 0 || length < 0 || offset > end || length > end - offset)
            {
                throw new InvalidDataException("A MicaSetup resource range is outside its containing stream: offset=" + offset + ", length=" + length + ", end=" + end + ".");
            }
        }

        private static long Align(long value, int alignment) { return checked((value + alignment - 1) & ~(alignment - 1)); }

        private static string ReadBinaryString(Stream stream, long end, int maximumBytes)
        {
            int length = Read7BitEncodedInt(stream, end);
            if (length < 0 || length > maximumBytes) { throw new InvalidDataException("A .resources string exceeds the configured parser limit."); }
            ValidateRange(stream.Position, length, end);
            if (length == 0) { return string.Empty; }
            if (length <= 512)
            {
                Span<byte> stackBuf = stackalloc byte[length];
                ReadExactly(stream, stackBuf);
                return StrictUtf8.GetString(stackBuf);
            }
            byte[] rented = ArrayPool<byte>.Shared.Rent(length);
            try
            {
                ReadExactly(stream, rented.AsSpan(0, length));
                return StrictUtf8.GetString(rented, 0, length);
            }
            finally { ArrayPool<byte>.Shared.Return(rented); }
        }

        private static string ReadResourceName(Stream stream, long end, int maximumBytes)
        {
            int length = Read7BitEncodedInt(stream, end);
            if (length < 0 || length > maximumBytes || (length & 1) != 0) { throw new InvalidDataException("A .resources name has an invalid UTF-16 byte length."); }
            ValidateRange(stream.Position, length, end);
            if (length == 0) { return string.Empty; }
            if (length <= 512)
            {
                Span<byte> stackBuf = stackalloc byte[length];
                ReadExactly(stream, stackBuf);
                return StrictUtf16Le.GetString(stackBuf);
            }
            byte[] rented = ArrayPool<byte>.Shared.Rent(length);
            try
            {
                ReadExactly(stream, rented.AsSpan(0, length));
                return StrictUtf16Le.GetString(rented, 0, length);
            }
            finally { ArrayPool<byte>.Shared.Return(rented); }
        }

        private static int Read7BitEncodedInt(Stream stream, long end)
        {
            int result = 0;
            for (int shift = 0; shift < 35; shift += 7)
            {
                if (stream.Position >= end) { throw new EndOfStreamException("A 7-bit encoded integer is truncated."); }
                byte value = ReadByte(stream);
                result |= (value & 0x7F) << shift;
                if ((value & 0x80) == 0) { return result; }
            }
            throw new InvalidDataException("A 7-bit encoded integer is malformed.");
        }

        private static byte ReadByte(Stream stream)
        {
            int value = stream.ReadByte();
            if (value < 0) { throw new EndOfStreamException(); }
            return (byte)value;
        }

        private static short ReadInt16(Stream stream) { return unchecked((short)ReadUInt16(stream)); }
        private static ushort ReadUInt16(Stream stream) { Span<byte> bytes = stackalloc byte[2]; ReadExactly(stream, bytes); return BinaryPrimitives.ReadUInt16LittleEndian(bytes); }
        private static int ReadInt32(Stream stream) { return unchecked((int)ReadUInt32(stream)); }
        private static uint ReadUInt32(Stream stream) { Span<byte> bytes = stackalloc byte[4]; ReadExactly(stream, bytes); return BinaryPrimitives.ReadUInt32LittleEndian(bytes); }
        private static long ReadInt64(Stream stream) { return unchecked((long)ReadUInt64(stream)); }
        private static ulong ReadUInt64(Stream stream) { Span<byte> bytes = stackalloc byte[8]; ReadExactly(stream, bytes); return BinaryPrimitives.ReadUInt64LittleEndian(bytes); }
        private static void ReadExactly(Stream stream, Span<byte> buffer) { int offset = 0; while (offset < buffer.Length) { int read = stream.Read(buffer.Slice(offset)); if (read <= 0) { throw new EndOfStreamException(); } offset += read; } }
    }
}
