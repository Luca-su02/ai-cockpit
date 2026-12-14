//go:build windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"unsafe"
)

type rect struct {
	Left, Top, Right, Bottom int32
}

type monitorInfo struct {
	CbSize    uint32
	RcMonitor rect
	RcWork    rect
	DwFlags   uint32
}

const monitorInfoFPrimary = 0x00000001

type displayBounds struct {
	X, Y, W, H int
	IsPrimary  bool
}

func findSecondaryMonitor() displayBounds {
	user32 := syscall.NewLazyDLL("user32.dll")
	enumProc := user32.NewProc("EnumDisplayMonitors")
	getInfoProc := user32.NewProc("GetMonitorInfoW")

	var displays []displayBounds
	cb := syscall.NewCallback(func(hMon uintptr, hdc uintptr, lprc uintptr, dwData uintptr) uintptr {
		var mi monitorInfo
		mi.CbSize = uint32(unsafe.Sizeof(mi))
		ret, _, _ := getInfoProc.Call(hMon, uintptr(unsafe.Pointer(&mi)))
		if ret != 0 {
			displays = append(displays, displayBounds{
				X:         int(mi.RcMonitor.Left),
				Y:         int(mi.RcMonitor.Top),
				W:         int(mi.RcMonitor.Right - mi.RcMonitor.Left),
				H:         int(mi.RcMonitor.Bottom - mi.RcMonitor.Top),
				IsPrimary: (mi.DwFlags & monitorInfoFPrimary) != 0,
			})
		}
		return 1
	})
	enumProc.Call(0, 0, cb, 0)

	// Prefer non-primary external display (e.g. 1920x720 bar screen)
	for _, d := range displays {
		if !d.IsPrimary {
			return d
		}
	}
	if len(displays) > 0 {
		return displays[0]
	}
	return displayBounds{X: 0, Y: 0, W: 1280, H: 480, IsPrimary: true}
}

func findBrowserExe() string {
	pf := os.Getenv("ProgramFiles")
	pf86 := os.Getenv("ProgramFiles(x86)")
	local := os.Getenv("LOCALAPPDATA")
	candidates := []string{
		filepath.Join(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
		filepath.Join(pf, "Microsoft", "Edge", "Application", "msedge.exe"),
		filepath.Join(pf, "Google", "Chrome", "Application", "chrome.exe"),
		filepath.Join(pf86, "Google", "Chrome", "Application", "chrome.exe"),
		filepath.Join(local, "Google", "Chrome", "Application", "chrome.exe"),
	}
	for _, c := range candidates {
		if c != "" {
			if _, err := os.Stat(c); err == nil {
				return c
			}
		}
	}
	return ""
}

func launchFramelessWindow(url string) {
	browser := findBrowserExe()
	if browser == "" {
		cmd := exec.Command("cmd", "/c", "start", "", url)
		cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
		_ = cmd.Start()
		return
	}

	mon := findSecondaryMonitor()
	profileDir := filepath.Join(os.Getenv("LOCALAPPDATA"), "AICockpit", "WebProfile")
	_ = os.MkdirAll(profileDir, 0755)

	args := []string{
		fmt.Sprintf("--app=%s", url),
		fmt.Sprintf("--user-data-dir=%s", profileDir),
		fmt.Sprintf("--window-position=%d,%d", mon.X, mon.Y),
		fmt.Sprintf("--window-size=%d,%d", mon.W, mon.H),
		"--no-first-run",
		"--no-default-browser-check",
		"--disable-features=TranslateUI",
	}
	// If we detected a dedicated secondary display, launch directly in fullscreen!
	if !mon.IsPrimary {
		args = append(args, "--start-fullscreen")
	}

	cmd := exec.Command(browser, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	_ = cmd.Start()
}

func startupVbsPath() string {
	return filepath.Join(os.Getenv("APPDATA"), "Microsoft", "Windows", "Start Menu", "Programs", "Startup", "AI-Cockpit.vbs")
}

func isWinAutoStartEnabled() bool {
	_, err := os.Stat(startupVbsPath())
	return err == nil
}

func setWinAutoStart(enabled bool) bool {
	p := startupVbsPath()
	if enabled {
		exe, err := os.Executable()
		if err != nil {
			return false
		}
		_ = os.MkdirAll(filepath.Dir(p), 0755)
		vbs := fmt.Sprintf("Set WshShell = CreateObject(\"WScript.Shell\")\r\nWshShell.Run \"\"\"%s\"\"\", 0, False\r\n", exe)
		_ = os.WriteFile(p, []byte(vbs), 0644)
	} else {
		_ = os.Remove(p)
	}
	return isWinAutoStartEnabled()
}

type memoryStatusEx struct {
	dwLength                uint32
	dwMemoryLoad            uint32
	ullTotalPhys            uint64
	ullAvailPhys            uint64
	ullTotalPageFile        uint64
	ullAvailPageFile        uint64
	ullTotalVirtual         uint64
	ullAvailVirtual         uint64
	ullAvailExtendedVirtual uint64
}

type fileTime struct {
	LowDateTime  uint32
	HighDateTime uint32
}

func ftToUint64(ft fileTime) uint64 {
	return (uint64(ft.HighDateTime) << 32) | uint64(ft.LowDateTime)
}

var (
	cpuMu      sync.Mutex
	hasPrevCPU bool
	prevIdle   uint64
	prevKernel uint64
	prevUser   uint64
	lastCPUPct = 0
)

func getWinSystemMetrics() (int, int) {
	kernel32 := syscall.NewLazyDLL("kernel32.dll")
	memProc := kernel32.NewProc("GlobalMemoryStatusEx")
	var ms memoryStatusEx
	ms.dwLength = uint32(unsafe.Sizeof(ms))
	ret, _, _ := memProc.Call(uintptr(unsafe.Pointer(&ms)))
	memPct := 50
	if ret != 0 {
		memPct = int(ms.dwMemoryLoad)
	}

	cpuPct := lastCPUPct
	sysTimesProc := kernel32.NewProc("GetSystemTimes")
	var idleFT, kernelFT, userFT fileTime
	r2, _, _ := sysTimesProc.Call(
		uintptr(unsafe.Pointer(&idleFT)),
		uintptr(unsafe.Pointer(&kernelFT)),
		uintptr(unsafe.Pointer(&userFT)),
	)
	if r2 != 0 {
		idle := ftToUint64(idleFT)
		kernel := ftToUint64(kernelFT)
		user := ftToUint64(userFT)
		cpuMu.Lock()
		if hasPrevCPU {
			di := idle - prevIdle
			dk := kernel - prevKernel
			du := user - prevUser
			total := dk + du
			if total > 0 && total >= di {
				cpuPct = int(((total - di) * 100) / total)
				if cpuPct < 0 {
					cpuPct = 0
				}
				if cpuPct > 100 {
					cpuPct = 100
				}
				lastCPUPct = cpuPct
			}
		}
		prevIdle, prevKernel, prevUser = idle, kernel, user
		hasPrevCPU = true
		cpuMu.Unlock()
	}
	return cpuPct, memPct
}

func focusWinEngine(engine string) {
	var keywords []string
	switch engine {
	case "antigravity":
		keywords = []string{"antigravity", "cursor", "windsurf", "visual studio code"}
	case "codex":
		keywords = []string{"codex", "windows terminal", "powershell", "cmd.exe", "cursor"}
	case "claude":
		keywords = []string{"claude", "windows terminal", "powershell", "cmd.exe", "cursor"}
	case "grok":
		keywords = []string{"grok", "windows terminal", "powershell", "cursor"}
	case "deepseek":
		keywords = []string{"deepseek", "windows terminal", "powershell", "cursor"}
	default:
		keywords = []string{"antigravity", "windows terminal", "cursor"}
	}

	user32 := syscall.NewLazyDLL("user32.dll")
	enumWindows := user32.NewProc("EnumWindows")
	isVisible := user32.NewProc("IsWindowVisible")
	getText := user32.NewProc("GetWindowTextW")
	showWindow := user32.NewProc("ShowWindow")
	setForeground := user32.NewProc("SetForegroundWindow")

	type winMatch struct {
		hwnd uintptr
		prio int
	}
	best := winMatch{prio: 999}
	buf := make([]uint16, 256)

	cb := syscall.NewCallback(func(hwnd uintptr, lparam uintptr) uintptr {
		vis, _, _ := isVisible.Call(hwnd)
		if vis == 0 {
			return 1
		}
		n, _, _ := getText.Call(hwnd, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
		if n == 0 {
			return 1
		}
		title := strings.ToLower(syscall.UTF16ToString(buf[:n]))
		if strings.Contains(title, "ai cockpit") {
			return 1
		}
		for i, kw := range keywords {
			if strings.Contains(title, kw) && i < best.prio {
				best = winMatch{hwnd: hwnd, prio: i}
				break
			}
		}
		return 1
	})
	enumWindows.Call(cb, 0)
	if best.hwnd != 0 {
		const swRestore = 9
		showWindow.Call(best.hwnd, swRestore)
		setForeground.Call(best.hwnd)
	}
}
