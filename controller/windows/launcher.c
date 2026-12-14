/* Launch the private bundled interpreter without a console or shell. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wchar.h>

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR arguments, int show) {
    static WCHAR folder[32768], application[32768], command[65536];
    STARTUPINFOW startup = { .cb = sizeof(STARTUPINFOW) };
    PROCESS_INFORMATION process;
    DWORD length = GetModuleFileNameW(NULL, folder, 32768);
    WCHAR *leaf = wcsrchr(folder, L'\\');
    BOOL testing = wcscmp(arguments, L"--self-test") == 0;
    BOOL on_sign_in = wcscmp(arguments, L"--startup") == 0;
    BOOL probing = wcscmp(arguments, L"--update-probe") == 0;
    BOOL recovery = wcscmp(arguments, L"--recover-update") == 0;
    (void)instance;
    (void)previous;
    (void)show;
    if (testing) AttachConsole(ATTACH_PARENT_PROCESS);
    if (length > 0 && length < 32768 && leaf) {
        *leaf = 0;
        if (swprintf(application, 32768, L"%ls\\runtime\\%ls", folder, testing ? L"python.exe" : L"pythonw.exe") > 0 &&
            swprintf(command, 65536, L"\"%ls\" -I -B \"%ls\\launch.pyw\"%ls",
                     application, folder, testing ? L" --self-test" : (probing ? L" --update-probe" :
                     (recovery ? L" --recover-update" : (on_sign_in ? L" --startup" : L"")))) > 0 &&
            CreateProcessW(application, command, NULL, NULL, FALSE, CREATE_DEFAULT_ERROR_MODE,
                           NULL, folder, &startup, &process)) {
            DWORD result = 0;
            CloseHandle(process.hThread);
            if (testing || probing) {
                WaitForSingleObject(process.hProcess, INFINITE);
                if (!GetExitCodeProcess(process.hProcess, &result)) result = 1;
            }
            CloseHandle(process.hProcess);
            return (int)result;
        }
    }
    MessageBoxW(NULL, L"Companion could not start. Extract the full folder again and open its application.",
                L"Polyform Slicer Companion", MB_OK | MB_ICONERROR);
    return 1;
}
