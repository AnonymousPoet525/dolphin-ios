// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include <gtest/gtest.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#include <share.h>
#endif

#include "Common/CommonTypes.h"
#include "Common/FileUtil.h"
#include "Common/IOFile.h"
#include "Common/StringUtil.h"
#include "Core/IOS/USB/Emulated/Skylanders/Skylander.h"
#include "Core/IOS/USB/Emulated/Skylanders/SkylanderFigure.h"
#include "Core/IOS/USB/Emulated/Skylanders/SkylanderFileLoader.h"

using IOS::HLE::USB::FIGURE_SIZE;
using IOS::HLE::USB::OpenSkylanderFile;
using IOS::HLE::USB::SkylanderFigure;
using IOS::HLE::USB::SkylanderFileStatus;
using IOS::HLE::USB::SkylanderPortal;

namespace
{
class SkylanderFileLoaderTest : public testing::Test
{
protected:
  SkylanderFileLoaderTest() : m_dir(File::CreateTempDir()) {}

  ~SkylanderFileLoaderTest() override
  {
    for (const std::string& path : m_read_only_files)
      SetReadOnly(path, false);
    if (!m_dir.empty())
      File::DeleteDirRecursively(m_dir);
  }

  void SetUp() override { ASSERT_FALSE(m_dir.empty()); }

  // Creates a real, encrypted figure dump the same way the desktop "Create" button does.
  std::string CreateFigure(const std::string& name, u16 id, u16 variant, std::array<u8, 4> nuid)
  {
    const std::string path = m_dir + "/" + name;
    SkylanderFigure figure(path);
    EXPECT_TRUE(figure.Create(id, variant, nuid));
    figure.Close();
    return path;
  }

  std::string CreateRawFile(const std::string& name, const std::vector<u8>& contents)
  {
    const std::string path = m_dir + "/" + name;
    File::IOFile file(path, "wb");
    EXPECT_TRUE(file.IsOpen());
    if (!contents.empty())
      EXPECT_TRUE(file.WriteBytes(contents.data(), contents.size()));
    return path;
  }

  static std::vector<u8> ReadAll(const std::string& path)
  {
    File::IOFile file(path, "rb");
    std::vector<u8> data(file.GetSize());
    if (!data.empty())
      EXPECT_TRUE(file.ReadBytes(data.data(), data.size()));
    return data;
  }

  // Reads a file without conflicting with a handle that already has it open for writing (on
  // Windows, std::ifstream opens with full sharing, unlike fopen).
  static std::vector<u8> ReadAllShared(const std::string& path)
  {
    std::ifstream stream(StringToPath(path), std::ios::binary);
    EXPECT_TRUE(stream.is_open());
    return std::vector<u8>(std::istreambuf_iterator<char>(stream), {});
  }

  // A stream holding a figure-sized file whose buffered writes succeed but whose flush to the OS
  // fails, so a failure can only be detected by checking Flush(). Null if this platform has no way
  // to set that up.
  std::FILE* OpenFlushFailingStream()
  {
#if defined(_WIN32)
    const std::string path = CreateFigure("flushfail" + std::to_string(m_flush_fail_count++) + ".sky",
                                          0x1D6, 0x3000, {1, 2, 3, 4});
    // The stream is opened for update, but the descriptor underneath only allows reading.
    const int fd = _wopen(UTF8ToWString(path).c_str(), _O_RDONLY | _O_BINARY);
    return fd < 0 ? nullptr : _fdopen(fd, "r+b");
#elif defined(__linux__)
    // Writes to /dev/full fail with ENOSPC; reads return zeros.
    return std::fopen("/dev/full", "r+b");
#else
    return nullptr;
#endif
  }

  // Returns false if the current user can still write to read-only files (e.g. running as root),
  // in which case read-only behavior can't be tested.
  bool MakeReadOnly(const std::string& path)
  {
    SetReadOnly(path, true);
    m_read_only_files.push_back(path);
    return !File::IOFile(path, "r+b").IsOpen();
  }

  static void SetReadOnly(const std::string& path, bool read_only)
  {
    namespace fs = std::filesystem;
    const fs::perms perms = read_only ? fs::perms::owner_read | fs::perms::group_read |
                                            fs::perms::others_read :
                                        fs::perms::owner_read | fs::perms::owner_write;
    std::error_code ec;
    fs::permissions(StringToPath(path), perms, fs::perm_options::replace, ec);
  }

  std::string m_dir;
  std::vector<std::string> m_read_only_files;
  int m_flush_fail_count = 0;
};
}  // namespace

TEST_F(SkylanderFileLoaderTest, LoadsValidDump)
{
  const std::string path = CreateFigure("spyro.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});
  const std::vector<u8> expected = ReadAll(path);
  ASSERT_EQ(expected.size(), FIGURE_SIZE);

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);
  EXPECT_FALSE(result.read_only);
  EXPECT_EQ(result.error_code, 0);
  EXPECT_EQ(result.file_size, FIGURE_SIZE);
  EXPECT_TRUE(result.file.IsOpen());
  EXPECT_EQ(result.file.Tell(), 0u);
  EXPECT_TRUE(std::equal(result.data.begin(), result.data.end(), expected.begin()));

  SkylanderPortal portal;
  EXPECT_EQ(portal.CalculateIDs(result.data), std::make_pair(u16(0x1D6), u16(0x3000)));
}

TEST_F(SkylanderFileLoaderTest, AcceptsLargerDumpLikeDesktop)
{
  std::vector<u8> contents(FIGURE_SIZE * 2, 0xAB);
  contents[0] = 0x42;
  const std::string path = CreateRawFile("big.dump", contents);

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);
  EXPECT_EQ(result.file_size, FIGURE_SIZE * 2);
  EXPECT_EQ(result.data[0], 0x42);
  EXPECT_EQ(result.data[FIGURE_SIZE - 1], 0xAB);
}

TEST_F(SkylanderFileLoaderTest, RejectsTruncatedDump)
{
  const std::string path = CreateRawFile("short.sky", std::vector<u8>(FIGURE_SIZE - 1, 0));

  auto result = OpenSkylanderFile(path);
  EXPECT_EQ(result.status, SkylanderFileStatus::TooSmall);
  EXPECT_EQ(result.file_size, FIGURE_SIZE - 1);
  EXPECT_FALSE(result.file.IsOpen());
}

TEST_F(SkylanderFileLoaderTest, RejectsEmptyFile)
{
  const std::string path = CreateRawFile("empty.sky", {});

  auto result = OpenSkylanderFile(path);
  EXPECT_EQ(result.status, SkylanderFileStatus::TooSmall);
  EXPECT_EQ(result.file_size, 0u);
  EXPECT_FALSE(result.file.IsOpen());
}

TEST_F(SkylanderFileLoaderTest, ReportsMissingFile)
{
  auto result = OpenSkylanderFile(m_dir + "/does-not-exist.sky");
  EXPECT_EQ(result.status, SkylanderFileStatus::OpenFailed);
  EXPECT_EQ(result.error_code, ENOENT);
  EXPECT_FALSE(result.file.IsOpen());
}

TEST_F(SkylanderFileLoaderTest, HandlesNonAsciiPath)
{
  // Files picked on iOS are passed as UTF-8 file system paths.
  const std::string path = CreateFigure("Sp\xC3\xBDro \xE2\x80\x93 T\xC3\xA9st.sky", 0x1D6, 0x3000,
                                        {0x01, 0x23, 0x45, 0x67});

  auto result = OpenSkylanderFile(path);
  EXPECT_EQ(result.status, SkylanderFileStatus::Success);
}

TEST_F(SkylanderFileLoaderTest, FallsBackToReadOnly)
{
  const std::string path = CreateFigure("readonly.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});
  if (!MakeReadOnly(path))
    GTEST_SKIP() << "Read-only files are writable by this user";

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);
  EXPECT_TRUE(result.read_only);
  EXPECT_EQ(result.error_code, 0);

  // The figure is usable on the portal; saving silently fails instead of crashing.
  const std::vector<u8> before = ReadAll(path);
  SkylanderPortal portal;
  const u8 slot = portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file)));
  ASSERT_NE(slot, 0xFF);
  std::array<u8, 0x10> block{};
  block.fill(0x5A);
  portal.GetSkylander(slot)->figure->SetBlock(8, block.data());
  EXPECT_TRUE(portal.RemoveSkylander(slot));
  EXPECT_EQ(ReadAll(path), before);
}

TEST_F(SkylanderFileLoaderTest, PortalSavesChangesBackToFile)
{
  const std::string path = CreateFigure("save.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);

  SkylanderPortal portal;
  const u8 slot = portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file)));
  ASSERT_NE(slot, 0xFF);

  std::array<u8, 0x10> block{};
  block.fill(0x5A);
  portal.GetSkylander(slot)->figure->SetBlock(8, block.data());
  EXPECT_TRUE(portal.RemoveSkylander(slot));

  const std::vector<u8> saved = ReadAll(path);
  ASSERT_EQ(saved.size(), FIGURE_SIZE);
  EXPECT_TRUE(std::equal(block.begin(), block.end(), saved.begin() + 8 * 0x10));
}

TEST_F(SkylanderFileLoaderTest, GameWritesAreFlushedWhileFigureIsLoaded)
{
  // If the app is force-closed while a figure is on the portal, progress the game has written must
  // already be in the file, not sitting in the C stdio buffer of the still-open handle.
  const std::string path = CreateFigure("flush.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});

  // Open with full sharing so the file can be inspected while the figure holds it open for writing
  // (plain fopen on Windows denies other handles). This is the same kind of buffered stdio stream
  // that OpenSkylanderFile returns.
#ifdef _WIN32
  std::FILE* stream = _wfsopen(UTF8ToWString(path).c_str(), L"r+b", _SH_DENYNO);
#else
  std::FILE* stream = std::fopen(path.c_str(), "r+b");
#endif
  ASSERT_NE(stream, nullptr);

  SkylanderPortal portal;
  const u8 slot = portal.LoadSkylander(std::make_unique<SkylanderFigure>(File::IOFile(stream)));
  ASSERT_NE(slot, 0xFF);

  std::array<u8, 0x10> block{};
  block.fill(0xA5);
  std::array<u8, 64> reply{};
  portal.WriteBlock(slot, 8, block.data(), reply.data());
  ASSERT_TRUE(portal.GetSkylander(slot)->figure->FileIsOpen());

  // Read through an independent handle that tolerates the figure's open write handle.
  const std::vector<u8> on_disk = ReadAllShared(path);
  ASSERT_EQ(on_disk.size(), FIGURE_SIZE);
  EXPECT_TRUE(std::equal(block.begin(), block.end(), on_disk.begin() + 8 * 0x10));

  EXPECT_TRUE(portal.GetSkylander(slot)->figure->Save());
  EXPECT_TRUE(portal.RemoveSkylander(slot));
}

TEST_F(SkylanderFileLoaderTest, SaveReportsWriteFailure)
{
  const std::string path = CreateFigure("ro_save.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});
  if (!MakeReadOnly(path))
    GTEST_SKIP() << "Read-only files are writable by this user";

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);
  ASSERT_TRUE(result.read_only);

  SkylanderFigure figure(std::move(result.file));
  EXPECT_FALSE(figure.Save());
}

TEST_F(SkylanderFileLoaderTest, SaveReportsFlushFailure)
{
  const auto open_failing_stream = [this] { return OpenFlushFailingStream(); };

  std::FILE* probe_stream = open_failing_stream();
  if (!probe_stream)
    GTEST_SKIP() << "No way to make a flush fail on this platform";

  // Confirm the setup: the write is accepted into the buffer, and only the flush fails.
  {
    File::IOFile probe(probe_stream);
    std::array<u8, FIGURE_SIZE> data{};
    ASSERT_TRUE(probe.ReadBytes(data.data(), data.size()));
    ASSERT_TRUE(probe.Seek(0, File::SeekOrigin::Begin));
    ASSERT_TRUE(probe.WriteBytes(data.data(), data.size()));
    ASSERT_FALSE(probe.Flush());
  }

  std::FILE* stream = open_failing_stream();
  ASSERT_NE(stream, nullptr);
  SkylanderFigure figure{File::IOFile(stream)};
  EXPECT_FALSE(figure.Save());
}

TEST_F(SkylanderFileLoaderTest, WriteFailureKeepsGameAckAndIsFlagged)
{
  // A failed save must not change what the emulated portal tells the game: the write is still
  // acknowledged and the data reads back from memory. The failure is flagged for the frontend.
  const std::string path = CreateFigure("ro_ack.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});
  if (!MakeReadOnly(path))
    GTEST_SKIP() << "Read-only files are writable by this user";

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);
  ASSERT_TRUE(result.read_only);

  SkylanderPortal portal;
  const u8 slot = portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file)));
  ASSERT_NE(slot, 0xFF);
  EXPECT_FALSE(portal.DidLastSaveFail(slot));

  std::array<u8, 0x10> block{};
  block.fill(0x3C);
  for (int attempt = 0; attempt < 2; attempt++)
  {
    std::array<u8, 64> reply{};
    portal.WriteBlock(slot, 8, block.data(), reply.data());
    EXPECT_EQ(reply[0], 'W');
    EXPECT_EQ(reply[1], 0x10 | slot);
    EXPECT_EQ(reply[2], 8);
    EXPECT_TRUE(portal.DidLastSaveFail(slot));
  }

  std::array<u8, 64> query{};
  portal.QueryBlock(slot, 8, query.data());
  EXPECT_EQ(query[1], 0x10 | slot);
  EXPECT_TRUE(std::equal(block.begin(), block.end(), query.begin() + 3));

  // Still flagged after removal, so the frontend can warn when the user clears the figure.
  EXPECT_TRUE(portal.RemoveSkylander(slot));
  EXPECT_TRUE(portal.DidLastSaveFail(slot));
}

TEST_F(SkylanderFileLoaderTest, SuccessfulSavesAreNotFlagged)
{
  const std::string path = CreateFigure("ok_flag.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});
  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);

  SkylanderPortal portal;
  const u8 slot = portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file)));
  ASSERT_NE(slot, 0xFF);

  std::array<u8, 0x10> block{};
  std::array<u8, 64> reply{};
  portal.WriteBlock(slot, 8, block.data(), reply.data());
  EXPECT_EQ(reply[1], 0x10 | slot);
  EXPECT_FALSE(portal.DidLastSaveFail(slot));

  EXPECT_TRUE(portal.RemoveSkylander(slot));
  EXPECT_FALSE(portal.DidLastSaveFail(slot));

  // Empty and out-of-range slots report no failure.
  EXPECT_FALSE(portal.DidLastSaveFail(MAX_SKYLANDERS - 1));
  EXPECT_FALSE(portal.DidLastSaveFail(MAX_SKYLANDERS));
}

TEST_F(SkylanderFileLoaderTest, FinalSaveFailureOnRemoveIsFlagged)
{
  // No game writes, so the only save is the one RemoveSkylander does.
  const std::string path = CreateFigure("ro_remove.sky", 0x1D6, 0x3000, {0x01, 0x23, 0x45, 0x67});
  if (!MakeReadOnly(path))
    GTEST_SKIP() << "Read-only files are writable by this user";

  auto result = OpenSkylanderFile(path);
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);

  SkylanderPortal portal;
  const u8 slot = portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file)));
  ASSERT_NE(slot, 0xFF);
  EXPECT_FALSE(portal.DidLastSaveFail(slot));

  EXPECT_TRUE(portal.RemoveSkylander(slot));
  EXPECT_TRUE(portal.DidLastSaveFail(slot));
}

TEST_F(SkylanderFileLoaderTest, CreateReportsSaveFailure)
{
  // Creating a figure whose file can't be written used to report success.
  std::FILE* stream = OpenFlushFailingStream();
  if (!stream)
    GTEST_SKIP() << "No way to make a flush fail on this platform";

  SkylanderFigure figure{File::IOFile(stream)};
  EXPECT_FALSE(figure.Create(0x1D6, 0x3000, std::array<u8, 4>{0x01, 0x23, 0x45, 0x67}));
  EXPECT_TRUE(figure.LastSaveFailed());
}

TEST_F(SkylanderFileLoaderTest, RepeatedLoadsAndSwapping)
{
  // Swap Force swappers are two figures (top and bottom halves); swapping one half is removing it
  // and loading another while the other half stays on the portal.
  const std::string top = CreateFigure("top.sky", 0x0BB8, 0x0000, {0x11, 0x11, 0x11, 0x11});
  const std::string bottom_a = CreateFigure("bottom_a.sky", 0x0FA0, 0x0000, {0x22, 0x22, 0x22, 0x22});
  const std::string bottom_b = CreateFigure("bottom_b.sky", 0x0FA1, 0x0000, {0x33, 0x33, 0x33, 0x33});

  SkylanderPortal portal;
  const auto load = [&](const std::string& path) {
    auto result = OpenSkylanderFile(path);
    EXPECT_EQ(result.status, SkylanderFileStatus::Success);
    return portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file)));
  };

  const u8 top_slot = load(top);
  const u8 bottom_a_slot = load(bottom_a);
  ASSERT_NE(top_slot, 0xFF);
  ASSERT_NE(bottom_a_slot, 0xFF);
  EXPECT_NE(top_slot, bottom_a_slot);

  EXPECT_TRUE(portal.RemoveSkylander(bottom_a_slot));
  const u8 bottom_b_slot = load(bottom_b);
  ASSERT_NE(bottom_b_slot, 0xFF);
  EXPECT_NE(bottom_b_slot, top_slot);

  // Putting a previously removed figure back returns it to the slot it last occupied.
  EXPECT_TRUE(portal.RemoveSkylander(top_slot));
  EXPECT_EQ(load(top), top_slot);
}

TEST_F(SkylanderFileLoaderTest, PortalFull)
{
  // Separate files: Windows doesn't allow opening a file that is already open for writing.
  const auto create = [&](u8 i) {
    return CreateFigure("figure" + std::to_string(i) + ".sky", 0x1D6, 0x3000,
                        {0x01, 0x23, 0x45, static_cast<u8>(i)});
  };

  SkylanderPortal portal;
  for (u8 i = 0; i < MAX_SKYLANDERS; i++)
  {
    auto result = OpenSkylanderFile(create(i));
    ASSERT_EQ(result.status, SkylanderFileStatus::Success);
    EXPECT_NE(portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file))),
              0xFF);
  }

  auto result = OpenSkylanderFile(create(MAX_SKYLANDERS));
  ASSERT_EQ(result.status, SkylanderFileStatus::Success);
  EXPECT_EQ(portal.LoadSkylander(std::make_unique<SkylanderFigure>(std::move(result.file))), 0xFF);
}

TEST_F(SkylanderFileLoaderTest, RemovingEmptySlotsIsSafe)
{
  // "Clear All" removes every slot, including ones that never held a figure.
  SkylanderPortal portal;
  for (u8 i = 0; i < MAX_SKYLANDERS; i++)
    EXPECT_FALSE(portal.RemoveSkylander(i));
}
