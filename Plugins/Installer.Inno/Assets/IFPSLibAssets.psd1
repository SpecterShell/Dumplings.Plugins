# License: GPL-3.0-or-later. This metadata describes redistributed MIT/BSD assets.
@{
  SourceRepository = 'https://github.com/Wack0/IFPSTools.NET.git'
  SourceCommit     = '5c56d48f5d56da8ada888bff08de80058cf9d531'
  TestedDotNetSdk  = '10.0.404'
  Assemblies       = @(
    @{
      Name     = 'NativeMemoryArray.dll'
      TypeName = 'Cysharp.Collections.ThrowHelper'
      Version  = '1.2.2.0'
      Sha256   = '1EC9C8DA7BA8C401EA0C6110A59227ED09F57B2431B0724E1F7EA5D922BC9916'
    }
    @{
      Name     = 'SharpFloat.dll'
      TypeName = 'SharpFloat.FloatingPoint.ExtF80'
      Version  = '1.0.4.0'
      Sha256   = 'EE8289EC20C8BB836739FBE9EB357928E34AD20A0F72EDD3897A5F56CEEED7D8'
    }
    @{
      Name         = 'IFPSLib.dll'
      TypeName     = 'IFPSLib.Script'
      Version      = '1.0.0.0'
      Sha256       = '9AA006D7B857520286BA3A3C967E138F376CB453A47C6B9BACAABCB3B2D40826'
      CodeViewPath = '/_/IFPSLib/IFPSLib.pdb'
    }
  )
}
