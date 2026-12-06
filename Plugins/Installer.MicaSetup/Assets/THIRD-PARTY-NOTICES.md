# Third-party notices

## MicaSetup

Source: <https://github.com/lemutec/MicaSetup>

In the checkout, `Plugins/Installer.MicaSetup` owns `Source/Managed/MicaSetup/MicaSetupReader.cs` and `Libraries/Installers/MicaSetup.psm1`. They independently implement the compiled Pack/Option configuration, WPF resource, payload, scope, ARP, and system-effect behavior documented by MicaSetup's MIT-licensed source. PackageModule does not distribute or load a MicaSetup assembly.
