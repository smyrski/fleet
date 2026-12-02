"""A planted module next to the scripts. If the loader added the script directory to
sys.path this would shadow the standard library's json."""

raise AssertionError("planted json.py was imported")
