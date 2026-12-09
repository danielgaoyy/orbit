import {
  Copy,
  Download,
  FilePenLine,
  FileSearch,
  FoldVertical,
  FolderTree,
  GitCompareArrows,
  GitFork,
  Globe,
  Layers,
  ListTodo,
  MessageCircleQuestion,
  Send,
  Settings,
  Shield,
  ShieldCheck,
  ShieldOff,
  Sparkles,
  SquarePen,
  SquareTerminal,
  Target,
  Terminal,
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
    case "verify":
      return ShieldCheck;
    case "diff":
      return GitCompareArrows;
    case "files":
      return FolderTree;
    case "browser":
      return Globe;
    case "compact":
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
      return Send;
    case "orbit-committee":
      return Users;
    case "orbit-advisor":
      return Sparkles;
    case "supervised":
      return Shield;
    case "auto":
      return ShieldCheck;
    case "edits":
    case "file_pen":
      return FilePenLine;
    case "full":
      return ShieldOff;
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
