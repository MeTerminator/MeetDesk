#include <shlobj.h>

extern "C" IProgressDialog *cliprdr_open_progress(const wchar_t *filename, ULONGLONG total)
{
	IProgressDialog *dialog = nullptr;
	if (FAILED(CoCreateInstance(CLSID_ProgressDialog, nullptr, CLSCTX_INPROC_SERVER,
	                            IID_PPV_ARGS(&dialog))))
		return nullptr;
	dialog->SetTitle(L"MeetDesk");
	dialog->SetLine(1, filename, FALSE, nullptr);
	dialog->SetProgress64(0, total);
	if (FAILED(dialog->StartProgressDialog(nullptr, nullptr, PROGDLG_AUTOTIME | PROGDLG_NOCANCEL, nullptr)))
	{
		dialog->Release();
		return nullptr;
	}
	return dialog;
}

extern "C" void cliprdr_update_progress(IProgressDialog *dialog, ULONGLONG bytes, ULONGLONG total)
{
	dialog->SetProgress64(bytes, total);
}

extern "C" void cliprdr_finish_progress(IProgressDialog *dialog)
{
	dialog->StopProgressDialog();
	dialog->Release();
}
