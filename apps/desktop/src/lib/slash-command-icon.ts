import {
  Activity,
  Blocks,
  BookOpen,
  Brain,
  CalendarClock,
  Copy,
  Cpu,
  Download,
  Eraser,
  FilePenLine,
  FilePlus2,
  FileSearch,
  Flame,
  FoldVertical,
  FolderTree,
  GitCompareArrows,
  GitFork,
  Globe,
  Layers,
  ListTodo,
  MessageCircleQuestion,
  PieChart,
  Plug,
  Repeat,
  RotateCcw,
  Send,
  Settings,
  Shield,
  ShieldCheck,
  ShieldOff,
  Sparkles,
  SquarePen,
  SquareTerminal,
  Swords,
  Target,
  Terminal,
  Timer,
  Users,
  Zap,
  type LucideIcon,
} from "lucide-react";

export function resolveSlashCommandIcon(id: string, iconKey = ""): LucideIcon {
  if (iconKey === "command" || id.startsWith("cmd:")) {
    return Terminal;
  }
  if (iconKey === "skill" || id.startsWith("skill:")) {
    return Sparkles;
  }
  if (iconKey === "mcp" || id.startsWith("mcp:")) {
    return Plug;
  }
  if (iconKey === "provider" || id.startsWith("provider:")) {
    return SquareTerminal;
  }
  switch (id || iconKey) {
    case "fork":
      return GitFork;
    case "btw":
      return MessageCircleQuestion;
    case "plan":
      return ListTodo;
    case "goal":
      return Target;
    case "review":
      return FileSearch;
    case "diff":
      return GitCompareArrows;
    case "files":
      return FolderTree;
    case "browser":
      return Globe;
    case "compact":
    case "compact-and":
      return FoldVertical;
    case "export":
      return Download;
    case "copy":
      return Copy;
    case "fast":
    case "zap":
      return Zap;
    case "orbit":
      return Layers;
    case "orbit-handoff":
    case "handoff":
      return Send;
    case "orbit-committee":
    case "committee":
      return Users;
    case "orbit-advisor":
    case "advisor":
      return Sparkles;
    case "supervised":
    case "mode":
      return Shield;
    case "auto":
      return ShieldCheck;
    case "edits":
    case "file_pen":
      return FilePenLine;
    case "full":
      return ShieldOff;
    case "model":
    case "cpu":
      return Cpu;
    case "effort":
    case "brain":
      return Brain;
    case "clear":
    case "eraser":
      return Eraser;
    case "rewind":
    case "undo":
    case "rotate_ccw":
      return RotateCcw;
    case "loop":
    case "repeat":
      return Repeat;
    case "monitor":
    case "timer":
      return Timer;
    case "grill-me":
    case "flame":
      return Flame;
    case "init":
    case "file_plus":
      return FilePlus2;
    case "skills":
    case "blocks":
      return Blocks;
    case "mcp":
    case "plug":
      return Plug;
    case "schedule":
    case "calendar_clock":
      return CalendarClock;
    case "context":
    case "pie_chart":
      return PieChart;
    case "doctor":
    case "activity":
      return Activity;
    case "arena":
    case "swords":
      return Swords;
    case "learn":
    case "book_open":
      return BookOpen;
    case "terminal":
      return SquareTerminal;
    case "new":
      return SquarePen;
    case "settings":
      return Settings;
    default:
      return Terminal;
  }
}
