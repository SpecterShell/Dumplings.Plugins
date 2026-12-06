# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

function Get-AppcastText ([Xml.XmlElement]$Element, [string]$Name, [string]$Namespace) {
  foreach ($Child in $Element.PSBase.ChildNodes) {
    if ($Child.PSBase.NodeType -eq [Xml.XmlNodeType]::Element -and $Child.PSBase.LocalName -ceq $Name -and $Child.PSBase.NamespaceURI -ceq $Namespace) {
      return $Child.PSBase.InnerText
    }
  }
}

function Get-AppcastExtension ([Xml.XmlElement]$Element, [string]$Name, [switch]$Attribute) {
  foreach ($Namespace in 'http://www.andymatuschak.org/xml-namespaces/sparkle', 'http://www.mp3tag.de/xml-namespaces/appcast') {
    if ($Attribute) {
      if ($Element.HasAttribute($Name, $Namespace)) { return $Element.GetAttribute($Name, $Namespace) }
    } else {
      $Value = Get-AppcastText $Element $Name $Namespace
      if ($null -ne $Value) { return $Value }
    }
  }
}

[Net.Http.HttpClient]$Client = $Services['http']
$Content = $Client.GetStringAsync([uri]$Options['Uri']).GetAwaiter().GetResult()
$Settings = [Xml.XmlReaderSettings]::new()
$Settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
$Settings.XmlResolver = $null
$Settings.MaxCharactersInDocument = 1MB
$Settings.CloseInput = $true
$Reader = [Xml.XmlReader]::Create([IO.StringReader]::new($Content), $Settings)
try {
  $Document = [Xml.XmlDocument]::new()
  $Document.XmlResolver = $null
  $Document.Load($Reader)
} finally { $Reader.Dispose() }

$Root = $Document.PSBase.DocumentElement
$AtomNamespace = 'http://www.w3.org/2005/Atom'
$Namespace = $Root.PSBase.NamespaceURI
$Namespaces = [Xml.XmlNamespaceManager]::new($Document.PSBase.NameTable)
$Namespaces.AddNamespace('atom', $AtomNamespace)
$IsAtom = $Root.PSBase.LocalName -ceq 'feed' -and $Namespace -ceq $AtomNamespace
if ($IsAtom) {
  $Entries = $Root.SelectNodes('atom:entry', $Namespaces)
} elseif ($Root.PSBase.LocalName -ceq 'rss' -and !$Namespace -and $Root.GetAttribute('version') -ceq '2.0') {
  $Channels = $Root.SelectNodes('channel')
  if ($Channels.Count -ne 1) { throw 'The RSS appcast must contain exactly one channel.' }
  $Entries = $Channels[0].SelectNodes('item')
} else { throw 'Expected an RSS 2.0 or Atom appcast.' }

[pscustomobject]@{
  Items = @(foreach ($Entry in $Entries) {
      $Categories = $Entry.SelectNodes(($IsAtom ? 'atom:category' : 'category'), $Namespaces)
      $Enclosures = $Entry.SelectNodes(($IsAtom ? 'atom:link[@rel="enclosure"]' : 'enclosure'), $Namespaces)
      [pscustomobject]@{
        Title              = Get-AppcastText $Entry 'title' $Namespace
        Categories         = [string[]]@(foreach ($Category in $Categories) { if ($IsAtom) { $Category.GetAttribute('term') } else { $Category.PSBase.InnerText } })
        Published          = Get-AppcastText $Entry ($IsAtom ? 'published' : 'pubDate') $Namespace
        Updated            = if ($IsAtom) { Get-AppcastText $Entry 'updated' $Namespace }
        Description        = Get-AppcastText $Entry ($IsAtom ? 'summary' : 'description') $Namespace
        Version            = Get-AppcastExtension $Entry 'version'
        ShortVersionString = Get-AppcastExtension $Entry 'shortVersionString'
        ReleaseNotesUrl    = Get-AppcastExtension $Entry 'releaseNotesLink'
        Enclosures         = @(foreach ($Enclosure in $Enclosures) {
            $Url = $Enclosure.GetAttribute(($IsAtom ? 'href' : 'url'))
            if ([string]::IsNullOrWhiteSpace($Url)) { throw 'The appcast contains an enclosure without a URL.' }
            [pscustomobject]@{
              Url                = $Url
              Length             = $Enclosure.GetAttribute('length')
              MediaType          = $Enclosure.GetAttribute('type')
              Version            = Get-AppcastExtension $Enclosure 'version' -Attribute
              ShortVersionString = Get-AppcastExtension $Enclosure 'shortVersionString' -Attribute
              OS                 = Get-AppcastExtension $Enclosure 'os' -Attribute
              DeltaFrom          = Get-AppcastExtension $Enclosure 'deltaFrom' -Attribute
            }
          })
      }
    })
}
