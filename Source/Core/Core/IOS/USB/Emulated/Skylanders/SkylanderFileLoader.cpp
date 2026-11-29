// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "Core/IOS/USB/Emulated/Skylanders/SkylanderFileLoader.h"

#include <cerrno>

namespace IOS::HLE::USB
{
static bool IsPermissionError(int error)
{
  return error == EACCES || error == EPERM || error == EROFS;
}

SkylanderFileOpenResult OpenSkylanderFile(const std::string& path)
{
  SkylanderFileOpenResult result;

  errno = 0;
  if (!result.file.Open(path, "r+b"))
  {
    const int read_write_error = errno;
    result.error_code = read_write_error;

    if (IsPermissionError(read_write_error))
    {
      // The location may be read-only (for example, some file providers). Use the figure without
      // saving rather than refusing to load it.
      errno = 0;
      if (result.file.Open(path, "rb"))
      {
        result.read_only = true;
        result.error_code = 0;
      }
      else if (errno != 0)
      {
        result.error_code = errno;
      }
    }

    if (!result.file.IsOpen())
    {
      result.status = SkylanderFileStatus::OpenFailed;
      return result;
    }
  }

  result.file_size = result.file.GetSize();
  if (result.file_size < FIGURE_SIZE)
  {
    result.file.Close();
    result.status = SkylanderFileStatus::TooSmall;
    return result;
  }

  if (!result.file.Seek(0, File::SeekOrigin::Begin) ||
      !result.file.ReadBytes(result.data.data(), result.data.size()) ||
      !result.file.Seek(0, File::SeekOrigin::Begin))
  {
    result.file.Close();
    result.status = SkylanderFileStatus::ReadFailed;
    return result;
  }

  result.status = SkylanderFileStatus::Success;
  return result;
}

std::string_view SkylanderFileStatusToString(SkylanderFileStatus status)
{
  switch (status)
  {
  case SkylanderFileStatus::Success:
    return "Success";
  case SkylanderFileStatus::OpenFailed:
    return "Failed to open the Skylander file";
  case SkylanderFileStatus::TooSmall:
    return "The Skylander file is too small to be a figure dump";
  case SkylanderFileStatus::ReadFailed:
    return "Failed to read the Skylander file";
  }
  return "Unknown error";
}
}  // namespace IOS::HLE::USB
