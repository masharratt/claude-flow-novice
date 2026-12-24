# read-smart.ps1 -Model <text>: one line of NVMe health numbers for the drive whose name contains <text>.
# Read-only: asks the drive for its health log (page 2), reads no user data, needs no admin rights.
param([Parameter(Mandatory=$true)][string]$Model)
$ErrorActionPreference='Stop'
$src=@'
using System;using System.Runtime.InteropServices;
public class NvmeHealth{
[DllImport("kernel32.dll",SetLastError=true,CharSet=CharSet.Unicode)]static extern IntPtr CreateFile(string n,uint a,uint s,IntPtr p,uint c,uint f,IntPtr t);
[DllImport("kernel32.dll",SetLastError=true)]static extern bool DeviceIoControl(IntPtr h,uint c,byte[] i,int il,byte[] o,int ol,out int r,IntPtr v);
[DllImport("kernel32.dll")]static extern bool CloseHandle(IntPtr h);
public static string Read(string id){
 IntPtr h=CreateFile("\\\\.\\PhysicalDrive"+id,0,3,IntPtr.Zero,3,0,IntPtr.Zero);
 if(h==new IntPtr(-1))throw new Exception("open error "+Marshal.GetLastWin32Error());
 byte[] b=new byte[560];int[] w={50,0,3,2,2,0,40,512,0,0,0,0};
 for(int i=0;i<w.Length;i++)BitConverter.GetBytes(w[i]).CopyTo(b,i*4);
 byte[] o=new byte[560];int r;
 bool ok=DeviceIoControl(h,0x2D1400,b,b.Length,o,o.Length,out r,IntPtr.Zero);int e=Marshal.GetLastWin32Error();CloseHandle(h);
 if(!ok)throw new Exception("ioctl error "+e);
 return string.Format("media_errors={0} spare={1} critical_warning={2} temp_c={3}",BitConverter.ToUInt64(o,48+160),o[48+3],o[48],BitConverter.ToUInt16(o,49)-273);
}}
'@
Add-Type $src
$d=@(Get-PhysicalDisk | Where-Object { $_.FriendlyName -like "*$Model*" })
if ($d.Count -ne 1) { Write-Output "error: $($d.Count) drives match $Model"; exit 2 }
Write-Output ("SMART " + [NvmeHealth]::Read($d[0].DeviceId))
