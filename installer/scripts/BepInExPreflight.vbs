' BepInEx preflight for the KingdomMod MSI.
'
' Runs as an immediate custom action before InstallValidate, so before
' InstallFiles or any other side effect (including on major upgrade). The
' game folder is read from the INSTALLFOLDER MSI property, never embedded
' in script text, so folder names cannot break or inject into this script.
'
' Return values are MSI custom action statuses: 1 = success (continue),
' 2 = user exit (declined; nothing has changed), 3 = failure.

Function BepInExMarkers(fso, gameDir)
    Dim markers
    markers = ""
    If fso.FolderExists(gameDir & "\BepInEx") Then
        markers = markers & "BepInEx folder; "
    End If
    If fso.FileExists(gameDir & "\winhttp.dll") And _
       fso.FileExists(gameDir & "\doorstop_config.ini") Then
        markers = markers & "winhttp.dll + doorstop_config.ini (UnityDoorstop); "
    End If
    If fso.FileExists(gameDir & "\.doorstop_version") Then
        markers = markers & ".doorstop_version; "
    End If
    If Len(markers) > 0 Then
        markers = Left(markers, Len(markers) - 2)
    End If
    BepInExMarkers = markers
End Function

Function BepInExPreflight()
    Dim gameDir, fso, markers, message, result
    gameDir = Session.Property("INSTALLFOLDER")
    If Len(gameDir) = 0 Then
        BepInExPreflight = 1
        Exit Function
    End If
    ' INSTALLFOLDER normally ends with a backslash; trim it for display.
    Do While Len(gameDir) > 3 And Right(gameDir, 1) = "\"
        gameDir = Left(gameDir, Len(gameDir) - 1)
    Loop

    Set fso = CreateObject("Scripting.FileSystemObject")
    markers = BepInExMarkers(fso, gameDir)
    If Len(markers) = 0 Then
        BepInExPreflight = 1
        Exit Function
    End If

    message = "BepInEx appears to be installed in this game folder:" & _
        vbCrLf & vbCrLf & gameDir & vbCrLf & vbCrLf & _
        "Detected: " & markers & vbCrLf & vbCrLf & _
        "KingdomMod is built on MelonLoader. BepInEx and MelonLoader cannot " & _
        "reliably run at the same time: the game may crash, or one loader's " & _
        "mods may stop working. KingdomMod does not remove or change your " & _
        "BepInEx install." & vbCrLf & vbCrLf & _
        "To use KingdomMod, remove BepInEx first (the BepInEx folder, " & _
        "winhttp.dll, doorstop_config.ini, and .doorstop_version if " & _
        "present), then run this installer again." & vbCrLf & vbCrLf & _
        "Choose Yes to continue installing KingdomMod anyway, or No to " & _
        "cancel without changing anything."

    On Error Resume Next
    ' vbYesNo + vbExclamation + vbDefaultButton2: No is the default.
    result = MsgBox(message, vbYesNo + vbExclamation + vbDefaultButton2, _
        "KingdomMod: BepInEx detected")
    If Err.Number <> 0 Then
        BepInExPreflight = 3
        Exit Function
    End If
    On Error GoTo 0

    If result = vbYes Then
        ' Only now, when a warning was actually shown and accepted, tell the
        ' deferred install script not to ask a second time.
        Session.Property("BEPINEXWARNINGSHOWN") = "1"
        BepInExPreflight = 1
    Else
        BepInExPreflight = 2
    End If
End Function
