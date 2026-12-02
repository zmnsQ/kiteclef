// Windows PowerShell 5.1 Add-Type source. Install one new root device using only
// the verified INF; all other device and package operations use inbox PnPUtil.
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace Kiteclef.Vdd {
    public static class Setup {
        static readonly Guid Display = new Guid("4d36e968-e325-11ce-bfc1-08002be10318");
        const uint DICD_GENERATE_ID = 1, SPDRP_HARDWAREID = 1, DIF_REGISTERDEVICE = 0x19,
            DIF_REMOVE = 5, DI_ENUMSINGLEINF = 0x10000, SPDIT_COMPATDRIVER = 2;

        [StructLayout(LayoutKind.Sequential)]
        struct Device { public uint Size; public Guid Class; public uint DevInst; public UIntPtr Reserved; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct InstallParams {
            public uint Size, Flags, FlagsEx;
            public IntPtr Parent, Callback, CallbackContext, Queue, ClassInstallReserved;
            public uint Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string DriverPath;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct Driver {
            public uint Size, Type; public UIntPtr Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Description;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Manufacturer;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Provider;
            public System.Runtime.InteropServices.ComTypes.FILETIME Date;
            public ulong Version;
        }

        [DllImport("setupapi.dll", SetLastError=true)] static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid cls, IntPtr parent);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupDiCreateDeviceInfoW(IntPtr set, string name, ref Guid cls, string desc, IntPtr parent, uint flags, ref Device device);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr set, ref Device device, uint prop, byte[] data, uint size);
        [DllImport("setupapi.dll", SetLastError=true)] static extern bool SetupDiCallClassInstaller(uint function, IntPtr set, ref Device device);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupDiGetDeviceInstallParamsW(IntPtr set, ref Device device, ref InstallParams p);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupDiSetDeviceInstallParamsW(IntPtr set, ref Device device, ref InstallParams p);
        [DllImport("setupapi.dll", SetLastError=true)] static extern bool SetupDiBuildDriverInfoList(IntPtr set, ref Device device, uint type);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupDiEnumDriverInfoW(IntPtr set, ref Device device, uint type, uint index, ref Driver driver);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupDiGetDeviceInstanceIdW(IntPtr set, ref Device device, StringBuilder id, uint size, IntPtr required);
        [DllImport("newdev.dll", SetLastError=true)] static extern bool DiInstallDevice(IntPtr parent, IntPtr set, ref Device device, ref Driver driver, uint flags, out bool reboot);
        [DllImport("setupapi.dll")] static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
        [DllImport("setupapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)] static extern bool SetupGetInfDriverStoreLocationW(string inf, IntPtr platform, string locale, StringBuilder store, uint size, out uint required);

        static void Check(bool ok, string operation) {
            if (!ok) throw new Win32Exception(Marshal.GetLastWin32Error(), operation);
        }

        public static string StoreInf(string publishedInf) {
            var store = new StringBuilder(32768);
            uint required;
            Check(SetupGetInfDriverStoreLocationW(publishedInf, IntPtr.Zero, null, store, (uint)store.Capacity, out required), "Locate the published INF in the driver store");
            return store.ToString();
        }

        public static string Install(string storeInf, out bool reboot) {
            if (storeInf.Length >= 260) throw new ArgumentException("INF exceeds SetupAPI's DriverPath limit.");
            var cls = Display;
            var set = SetupDiCreateDeviceInfoList(ref cls, IntPtr.Zero);
            Check(set != new IntPtr(-1), "Open Display device information set");
            var device = new Device { Size = (uint)Marshal.SizeOf(typeof(Device)) };
            bool registered = false;
            try {
                Check(SetupDiCreateDeviceInfoW(set, "MttVDD", ref cls, null, IntPtr.Zero, DICD_GENERATE_ID, ref device), "Create MttVDD device information");
                byte[] ids = Encoding.Unicode.GetBytes("Root\\MttVDD\0\0");
                Check(SetupDiSetDeviceRegistryPropertyW(set, ref device, SPDRP_HARDWAREID, ids, (uint)ids.Length), "Assign Root\\MttVDD hardware ID");
                Check(SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, ref device), "Register MttVDD root device");
                registered = true;
                var p = new InstallParams { Size = (uint)Marshal.SizeOf(typeof(InstallParams)) };
                Check(SetupDiGetDeviceInstallParamsW(set, ref device, ref p), "Read device install parameters");
                p.Flags |= DI_ENUMSINGLEINF;
                p.DriverPath = storeInf;
                Check(SetupDiSetDeviceInstallParamsW(set, ref device, ref p), "Select the pinned INF");
                Check(SetupDiBuildDriverInfoList(set, ref device, SPDIT_COMPATDRIVER), "Find compatible models in pinned INF");
                var driver = new Driver { Size = (uint)Marshal.SizeOf(typeof(Driver)) };
                Check(SetupDiEnumDriverInfoW(set, ref device, SPDIT_COMPATDRIVER, 0, ref driver), "Find the MttVDD driver");
                var id = new StringBuilder(256);
                Check(SetupDiGetDeviceInstanceIdW(set, ref device, id, (uint)id.Capacity, IntPtr.Zero), "Read the new device instance ID");
                Check(DiInstallDevice(IntPtr.Zero, set, ref device, ref driver, 0, out reboot), "Install MttVDD on the new device");
                return id.ToString();
            } catch {
                if (registered) Check(SetupDiCallClassInstaller(DIF_REMOVE, set, ref device), "Roll back the new device");
                throw;
            } finally {
                SetupDiDestroyDeviceInfoList(set);
            }
        }
    }
}
