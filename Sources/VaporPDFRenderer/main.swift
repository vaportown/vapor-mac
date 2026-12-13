// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import VaporPDFWire

guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == PDFPage.launchFlag,
      let size = PDFPage.Size(rawValue: CommandLine.arguments[2]) else { exit(2) }
exit(PDFPage.drawFirstPage(size: size) ? 0 : 1)
