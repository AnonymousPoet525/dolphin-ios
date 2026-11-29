// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <array>
#include <string>
#include <string_view>

#include "Common/CommonTypes.h"
#include "Common/IOFile.h"
#include "Core/IOS/USB/Emulated/Skylanders/SkylanderFigure.h"

namespace IOS::HLE::USB
{
enum class SkylanderFileStatus
{
  Success,
  // The file could not be opened at all (missing, or no permission to access it).
  OpenFailed,
  // The file is shorter than a full figure dump (FIGURE_SIZE bytes).
  TooSmall,
  // An I/O error occurred while reading the dump.
  ReadFailed,
};

struct SkylanderFileOpenResult
{
  SkylanderFileStatus status = SkylanderFileStatus::OpenFailed;
  // True if write access was denied and the file was opened read-only instead. The figure is
  // usable, but changes the game makes to it will not be saved back to the file.
  bool read_only = false;
  // errno from the failed open, or 0 if opening succeeded.
  int error_code = 0;
  u64 file_size = 0;
  // Positioned at the start of the file. Only open when status is Success.
  File::IOFile file;
  // The first FIGURE_SIZE bytes of the file. Only valid when status is Success.
  std::array<u8, FIGURE_SIZE> data{};
};

// Opens a Skylander figure dump and reads its contents. Read/write access is tried first so the
// game can save progress back to the file; if that is refused with a permission error the file is
// opened read-only. The validation rules match the desktop loader: any file of at least
// FIGURE_SIZE bytes is accepted, and only the first FIGURE_SIZE bytes are used.
SkylanderFileOpenResult OpenSkylanderFile(const std::string& path);

std::string_view SkylanderFileStatusToString(SkylanderFileStatus status);
}  // namespace IOS::HLE::USB
