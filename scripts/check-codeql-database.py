# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Verify the producer identity embedded by CodeQL before publishing a database."""
from pathlib import Path
import re
import sys
from xml.etree import ElementTree
from zipfile import ZipFile


def verify(file, language, sha):
    if language not in ('python', 'swift') or not re.fullmatch('[a-f0-9]{40}', sha):
        raise ValueError('Invalid release database identity')
    with ZipFile(file) as archive:
        for member in ('codeql-database.yml', 'src.zip', '.dbinfo'):
            name = f'{language}/{member}'
            if archive.namelist().count(name) != 1 or archive.getinfo(name).file_size == 0:
                raise ValueError(f'Invalid database member: {name}')
        metadata = archive.getinfo(f'{language}/.dbinfo')
        if metadata.file_size > 1_048_576:
            raise ValueError('Unexpected database identity metadata size')
        identity = ElementTree.fromstring(archive.read(metadata))
        if identity.findtext('primaryLanguage') != language or identity.findtext('creationMetadata/sha') != sha:
            raise ValueError(f'Database is not the {language} analysis of {sha}')


if __name__ == '__main__':
    verify(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
