# 文档预览夹具

这些文件为本任务生成的无隐私样本，不来自用户文档，不进入 App 发布资源。

- document.docx：三页图文、表格和原生公式，验证 Bailey 从正文读到末页且不改原件。
- deck.pptx：三张幻灯片，各有图片、形状和独立结束标记。
- workbook.xlsx：三个普通工作表，各有不同名称和末尾单元格标记。
- document.pdf：三页中文、图片、查找标记和表单；locked.pdf 要求密码，no-copy.pdf 禁止复制。
- PDF/：最小生成 PDF，分别检查页内／本机 HTTP 链接、主动动作边界和 180 页查找取消。

Office 文件由 python-docx、python-pptx、openpyxl 生成。
生成工具只在本任务临时环境中运行；测试读取固定字节，不依赖这些 Python 包或 Office 安装。
损坏、假后缀、展开量边界和更新竞态由 XCTest 从固定夹具建立临时变体，原始文件不写回。
