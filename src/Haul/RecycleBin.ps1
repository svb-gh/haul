# Moves a file to the Recycle Bin, and never deletes it for good.

# Where Windows can't recycle, it deletes permanently instead, and the usual calls don't say so.
# Two safeguards, neither of which guesses from the drive type or the file size:
#  - Before IFileOperation deletes, it asks a callback, and tells it whether the file will be
#    recycled. On a drive without a Recycle Bin the answer is no, and the callback stops it.
#  - For a file too large for the Recycle Bin the answer is still yes (tested on Windows 11), and
#    the file is then gone. So the file first gets a second name (an NTFS hard link: instant, and
#    no extra space). If it didn't reach the Recycle Bin, that name is renamed back.
# PowerShell can't declare or implement COM interfaces, hence the C#.
$script:HaulRecycleBinSource = @'
using System;
using System.Runtime.InteropServices;

namespace Haul
{
    // The order of the methods is the interface's binary layout. Unused ones only hold their place,
    // so their parameters are left out.
    [ComImport, Guid("947aab5f-0a5c-4c13-b4d6-4bf7836fc9f8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IFileOperation
    {
        void Advise(IFileOperationProgressSink sink, out uint cookie);
        void Unadvise(uint cookie);
        void SetOperationFlags(uint flags);
        void SetProgressMessage();
        void SetProgressDialog();
        void SetProperties();
        void SetOwnerWindow();
        void ApplyPropertiesToItem();
        void ApplyPropertiesToItems();
        void RenameItem();
        void RenameItems();
        void MoveItem();
        void MoveItems();
        void CopyItem();
        void CopyItems();
        void DeleteItem(IntPtr item, IntPtr sink);
        void DeleteItems();
        void NewItem();
        [PreserveSig] int PerformOperations();
        void GetAnyOperationsAborted();
    }

    // Public, because COM calls back into it. Every method returns an HRESULT.
    [ComVisible(true), Guid("04b0f1a7-9490-44bc-96e1-4296a31252e2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IFileOperationProgressSink
    {
        [PreserveSig] int StartOperations();
        [PreserveSig] int FinishOperations(int result);
        [PreserveSig] int PreRenameItem(uint flags, IntPtr item, IntPtr newName);
        [PreserveSig] int PostRenameItem(uint flags, IntPtr item, IntPtr newName, int result, IntPtr created);
        [PreserveSig] int PreMoveItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName);
        [PreserveSig] int PostMoveItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName, int result, IntPtr created);
        [PreserveSig] int PreCopyItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName);
        [PreserveSig] int PostCopyItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName, int result, IntPtr created);
        [PreserveSig] int PreDeleteItem(uint flags, IntPtr item);
        [PreserveSig] int PostDeleteItem(uint flags, IntPtr item, int result, IntPtr created);
        [PreserveSig] int PreNewItem(uint flags, IntPtr folder, IntPtr newName);
        [PreserveSig] int PostNewItem(uint flags, IntPtr folder, IntPtr newName, IntPtr template, uint attributes, int result, IntPtr created);
        [PreserveSig] int UpdateProgress(uint total, uint soFar);
        [PreserveSig] int ResetTimer();
        [PreserveSig] int PauseTimer();
        [PreserveSig] int ResumeTimer();
    }

    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    public sealed class RecycleOnlySink : IFileOperationProgressSink
    {
        const uint DeleteRecycleIfPossible = 0x80; // TSF_DELETE_RECYCLE_IF_POSSIBLE
        const int Abort = unchecked((int)0x80004004); // E_ABORT

        public bool Refused { get; private set; }
        public bool Recycled { get; private set; }

        public int PreDeleteItem(uint flags, IntPtr item)
        {
            if ((flags & DeleteRecycleIfPossible) != 0) return 0;
            Refused = true;
            return Abort;
        }

        public int PostDeleteItem(uint flags, IntPtr item, int result, IntPtr created)
        {
            // "created" is the item in the Recycle Bin.
            if (result >= 0 && created != IntPtr.Zero) Recycled = true;
            return 0;
        }

        public int StartOperations() { return 0; }
        public int FinishOperations(int result) { return 0; }
        public int PreRenameItem(uint flags, IntPtr item, IntPtr newName) { return 0; }
        public int PostRenameItem(uint flags, IntPtr item, IntPtr newName, int result, IntPtr created) { return 0; }
        public int PreMoveItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName) { return 0; }
        public int PostMoveItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName, int result, IntPtr created) { return 0; }
        public int PreCopyItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName) { return 0; }
        public int PostCopyItem(uint flags, IntPtr item, IntPtr folder, IntPtr newName, int result, IntPtr created) { return 0; }
        public int PreNewItem(uint flags, IntPtr folder, IntPtr newName) { return 0; }
        public int PostNewItem(uint flags, IntPtr folder, IntPtr newName, IntPtr template, uint attributes, int result, IntPtr created) { return 0; }
        public int UpdateProgress(uint total, uint soFar) { return 0; }
        public int ResetTimer() { return 0; }
        public int PauseTimer() { return 0; }
        public int ResumeTimer() { return 0; }
    }

    public static class RecycleBin
    {
        // No progress window, questions or error boxes. FOFX_RECYCLEONDELETE asks for recycling,
        // and FOFX_EARLYFAILURE stops at the first error.
        const uint Flags = 0x4 | 0x10 | 0x400 | 0x00080000 | 0x00100000;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool CreateHardLinkW(string name, string existing, IntPtr security);

        // Returns 0, or the Windows error code. Both paths must be full paths.
        public static int CreateHardLink(string name, string existing)
        {
            return CreateHardLinkW(Extended(name), Extended(existing), IntPtr.Zero) ? 0 : Marshal.GetLastWin32Error();
        }

        // Without this prefix, the call fails for paths over 260 characters.
        static string Extended(string path)
        {
            if (path.StartsWith(@"\\?\")) return path;
            if (path.StartsWith(@"\\")) return @"\\?\UNC\" + path.Substring(2);
            return @"\\?\" + path;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        static extern int SHCreateItemFromParsingName(string path, IntPtr bindContext, ref Guid iid, out IntPtr item);

        // Returns true only if the file is now in the Recycle Bin. "refused" means that Windows
        // would have deleted it for good, so nothing was done. "result" is for the error message.
        public static bool TrySend(string path, out bool refused, out int result)
        {
            refused = false;
            Guid shellItem = new Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe"); // IShellItem
            IntPtr item;
            result = SHCreateItemFromParsingName(path, IntPtr.Zero, ref shellItem, out item);
            if (result < 0) return false;

            object operation = null;
            try
            {
                operation = Activator.CreateInstance(
                    Type.GetTypeFromCLSID(new Guid("3ad05575-8857-4850-9277-11b85bdb8e09")));
                IFileOperation fileOperation = (IFileOperation)operation;
                RecycleOnlySink sink = new RecycleOnlySink();
                uint cookie;
                // The sink must be in place before anything is queued, so that it can refuse.
                fileOperation.Advise(sink, out cookie);
                fileOperation.SetOperationFlags(Flags);
                fileOperation.DeleteItem(item, IntPtr.Zero);
                result = fileOperation.PerformOperations();
                fileOperation.Unadvise(cookie);
                refused = sink.Refused;
                return sink.Recycled;
            }
            finally
            {
                if (operation != null) Marshal.FinalReleaseComObject(operation);
                Marshal.Release(item);
            }
        }
    }
}
'@

function Import-HaulRecycleBinType {
    if (-not ('Haul.RecycleBin' -as [type])) {
        Add-Type -TypeDefinition $script:HaulRecycleBinSource
    }
}

# Gives a file a second name. Returns 0, or the Windows error code. Separate, so tests can replace it.
function New-HaulHardLink {
    param([string]$Path, [string]$Target)

    Import-HaulRecycleBinType
    [Haul.RecycleBin]::CreateHardLink($Path, $Target)
}

# Ends the use of the second name: brings the file back if it was lost, or else drops the name.
function Remove-HaulSpareName {
    param([string]$Spare, [string]$Path, [bool]$Recycled)

    if (-not $Recycled -and -not (Test-Path -LiteralPath $Path)) {
        try {
            [IO.File]::Move($Spare, $Path)
        } catch {
            throw "Couldn't give '$Path' its name back. The file is safe as '$Spare'. $($_.Exception.Message)"
        }
        return
    }
    try {
        # Both names share their attributes, and a read-only name can't be removed.
        $attributes = [IO.File]::GetAttributes($Spare)
        $readOnly = $attributes.HasFlag([IO.FileAttributes]::ReadOnly)
        if ($readOnly) {
            [IO.File]::SetAttributes($Spare, $attributes -band (-bnot [IO.FileAttributes]::ReadOnly))
        }
        [IO.File]::Delete($Spare)
        if ($readOnly -and -not $Recycled) { [IO.File]::SetAttributes($Path, $attributes) }
    } catch {
        Write-Warning "Couldn't remove '$Spare', an extra name for a file Haul tried to replace: $($_.Exception.Message)"
    }
}

# Separate, so tests can replace it. Throws, and keeps the file, if it can't be recycled.
function Remove-HaulFileToRecycleBin {
    param([string]$Path)

    Import-HaulRecycleBinType
    if (-not [IO.File]::Exists($Path)) { throw "There is no file '$Path'." }

    # In the same folder, because a hard link can't cross drives. The name doesn't include the
    # file's own, which may already be as long as Windows allows.
    $spare = [IO.Path]::Combine(
        [IO.Path]::GetDirectoryName($Path), "haul-keep-$([guid]::NewGuid().ToString('N')).tmp")
    $linkError = New-HaulHardLink -Path $spare -Target $Path
    if ($linkError -ne 0) {
        throw "'$Path' was left as it is, because Haul can't protect it while moving it to the " +
            "Recycle Bin (Windows error $linkError). The drive may not support hard links."
    }

    $refused = $false
    $result = 0
    $recycled = $false
    try {
        $recycled = [Haul.RecycleBin]::TrySend($Path, [ref]$refused, [ref]$result)
    } finally {
        Remove-HaulSpareName -Spare $spare -Path $Path -Recycled $recycled
    }
    if ($recycled) { return }

    # A result that isn't an error means that Windows went ahead without recycling.
    if ($refused -or $result -ge 0) {
        throw "Windows can't put '$Path' in the Recycle Bin, so it was kept. " +
            'The drive may have no Recycle Bin, or the file may be too large for it.'
    }
    throw ("Couldn't put '$Path' in the Recycle Bin (error 0x{0:X8}). " -f $result) +
        'It may be open in another program.'
}
